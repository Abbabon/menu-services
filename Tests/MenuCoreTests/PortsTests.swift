import Testing
import Foundation
@testable import MenuCore

private func mf(_ id: String, port: Int? = nil) -> Manifest {
    Manifest(id: id, name: id, icon: "x", run: ["true"], cwd: URL(fileURLWithPath: "/"), env: [:], staleAfter: 10,
             actions: [], file: URL(fileURLWithPath: "/x"), port: port)
}

@Test func assignPorts() {
    #expect(assignPorts([mf("a", port: 8791)], saved: [:]) == ["a": 8791])
    let r = assignPorts([mf("b"), mf("c")], saved: [:])
    #expect(r["b"] == 8800 && r["c"] == 8801)
    #expect(assignPorts([mf("b")], saved: ["b": 8850])["b"] == 8850)
    #expect(assignPorts([mf("a", port: 8850), mf("b")], saved: ["b": 8850])["b"] == 8800)
    let g = assignPorts([mf("c")], saved: ["gone": 8800])
    #expect(g["c"] == 8801 && g["gone"] == 8800)
    let o = assignPorts([mf("b"), mf("c")], saved: ["b": 9000, "c": 8700])
    #expect(Ports.auto.contains(o["b"]!) && Ports.auto.contains(o["c"]!) && o["b"] != o["c"])
}

@Test func isListeningSeesAListener() {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let size = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) } }
    #expect(listen(fd, 1) == 0)
    var len = size
    _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
    let port = Int(UInt16(bigEndian: addr.sin_port))
    #expect(isListening(port: port))
    close(fd)
    #expect(!isListening(port: port))
}

@Test func wantedTailnetPortFollowsListener() {
    #expect(wantedTailnetPort(port: 8791, paused: false, listening: false, served: nil) == nil)
    #expect(wantedTailnetPort(port: 8791, paused: false, listening: true, served: nil) == 8791)
    #expect(wantedTailnetPort(port: 8791, paused: false, listening: false, served: 8791) == 8791)  // crash
    #expect(wantedTailnetPort(port: 8791, paused: true, listening: true, served: 8791) == nil)
    #expect(wantedTailnetPort(port: 8792, paused: false, listening: false, served: 8791) == nil)
    #expect(wantedTailnetPort(port: nil, paused: false, listening: true, served: nil) == nil)
}
