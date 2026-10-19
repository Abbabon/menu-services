import Foundation

public enum Ports {
    public static let homepage = 8700
    public static let auto = 8800...8899
}

/// `saved` merged with each manifest's effective port: its declared one, else its saved one when still usable,
/// else the lowest free port in `Ports.auto`. Saved ports of ids not in `manifests` stay (and stay reserved).
public func assignPorts(_ manifests: [Manifest], saved: [String: Int]) -> [String: Int] {
    var result = saved
    let declared = Set(manifests.compactMap(\.port))
    let ids = Set(manifests.map(\.id))
    var taken = declared.union([Ports.homepage]).union(saved.filter { !ids.contains($0.key) }.values)
    for m in manifests {
        if let p = m.port { result[m.id] = p; continue }
        if let p = saved[m.id], Ports.auto.contains(p), !taken.contains(p) { taken.insert(p); result[m.id] = p; continue }
        if let p = Ports.auto.first(where: { !taken.contains($0) }) { taken.insert(p); result[m.id] = p }
        else { result[m.id] = nil }
    }
    return result
}

/// True when something accepts TCP connections on 127.0.0.1:`port`. Non-blocking connect, waits up to `timeout`.
public func isListening(port: Int, timeout: TimeInterval = 0.2) -> Bool {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = in_port_t(UInt16(truncatingIfNeeded: port)).bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let r = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    if r == 0 { return true }
    guard errno == EINPROGRESS else { return false }
    var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
    guard poll(&p, 1, Int32(timeout * 1000)) > 0 else { return false }
    var err: Int32 = 0, len = socklen_t(MemoryLayout<Int32>.size)
    return getsockopt(fd, SOL_SOCKET, SO_ERROR, &err, &len) == 0 && err == 0
}

/// Port to serve on the tailnet for a module: its port while it is listening, kept through a crash (not
/// listening, but already served on that same port), nil when paused, portless, or moved to a port not up yet.
public func wantedTailnetPort(port: Int?, paused: Bool, listening: Bool, served: Int?) -> Int? {
    guard let port, !paused else { return nil }
    return listening || served == port ? port : nil
}

/// A worker launched without `MENU_TAILNET_URL` (Tailscale was down) should be relaunched once its port is
/// served without error. Setting the URL afterwards makes this false, so it fires once per nil -> URL change.
public func needsTailnetURL(have: String?, served: Bool, error: String?) -> Bool {
    have == nil && served && error == nil
}
