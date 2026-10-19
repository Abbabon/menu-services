import Foundation
import Network

public struct HTTPRequest: Sendable {
    public let method, path: String
    public let headers: [String: String]
    public let body: Data
    public enum Parse { case incomplete, invalid, done(HTTPRequest) }

    /// Parses one request from `d`; `.incomplete` until the headers and `Content-Length` body bytes have arrived.
    public static func parse(_ d: Data) -> Parse {
        let sep = Data("\r\n\r\n".utf8)
        guard let end = d.range(of: sep) else { return .incomplete }
        let lines = String(decoding: d[d.startIndex..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/"), parts[1].hasPrefix("/"), !parts[0].isEmpty else { return .invalid }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            guard let c = l.firstIndex(of: ":") else { return .invalid }
            let name = l[..<c]
            // Smuggling guards: no whitespace around the name, no repeated Content-Length, no Transfer-Encoding.
            guard !name.isEmpty, name.allSatisfy({ !$0.isWhitespace }) else { return .invalid }
            let key = name.lowercased()
            guard key != "transfer-encoding", !(key == "content-length" && headers[key] != nil) else { return .invalid }
            headers[key] = l[l.index(after: c)...].trimmingCharacters(in: .whitespaces)
        }
        var len = 0
        if let v = headers["content-length"] {
            guard let n = Int(v), n >= 0 else { return .invalid }
            len = n
        }
        let body = d[end.upperBound...]
        guard body.count >= len else { return .incomplete }
        let path = String(parts[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0])
        return .done(HTTPRequest(method: String(parts[0]), path: path, headers: headers, body: Data(body.prefix(len))))
    }
}

public struct HTTPResponse: Sendable {
    public var status: Int
    public var headers: [String: String]
    public var body: Data

    public init(status: Int, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }

    public static func json(_ status: Int, _ v: some Encodable) -> HTTPResponse {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return HTTPResponse(status: status, headers: ["Content-Type": "application/json"], body: (try? e.encode(v)) ?? Data("null".utf8))
    }

    public func serialized() -> Data {
        var h = headers
        h["Content-Length"] = String(body.count)
        h["Connection"] = "close"
        h["Cache-Control"] = "no-store"
        h["X-Content-Type-Options"] = "nosniff"
        var out = "HTTP/1.1 \(status) \(HTTPURLResponse.localizedString(forStatusCode: status).capitalized)\r\n"
        for (k, v) in h.sorted(by: { $0.key < $1.key }) { out += "\(k): \(v)\r\n" }
        return Data((out + "\r\n").utf8) + body
    }
}

public final class HTTPServer: @unchecked Sendable {
    public typealias Handler = @Sendable (HTTPRequest, @escaping @Sendable (HTTPResponse) -> Void) -> Void
    static let maxRequest = 64 * 1024
    static let requestTimeout: TimeInterval = 10

    private let requestedPort: Int
    private let handler: Handler
    private let queue = DispatchQueue(label: "menu.http")
    private let lock = NSLock()
    private var listener: NWListener?
    private var _port: Int?
    private var _failure: String?

    public init(port: Int, handler: @escaping Handler) { requestedPort = port; self.handler = handler }

    public var port: Int? { lock.withLock { _port } }
    public var failure: String? { lock.withLock { _failure } }

    public func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let p = UInt16(exactly: requestedPort), let port = NWEndpoint.Port(rawValue: p) else {
            lock.withLock { _failure = "invalid port \(requestedPort)" }
            throw URLError(.badURL)
        }
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
        let l = try NWListener(using: params)
        l.stateUpdateHandler = { [weak self, weak l] state in
            guard let self else { return }
            self.lock.withLock {
                switch state {
                case .ready: self._port = l?.port.map { Int($0.rawValue) }; self._failure = nil
                case .failed(let e): self._port = nil; self._failure = "\(e)"
                case .waiting(let e): self._failure = "\(e)"
                default: break
                }
            }
        }
        l.newConnectionHandler = { [weak self] c in self?.accept(c) }
        lock.withLock { listener = l }
        l.start(queue: queue)
    }

    public func stop() {
        let l = lock.withLock { () -> NWListener? in defer { listener = nil; _port = nil }; return listener }
        l?.cancel()
    }

    private func accept(_ c: NWConnection) {
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.requestTimeout) { c.cancel() }  // no-op once already cancelled
        read(c, Data())
    }

    private func read(_ c: NWConnection, _ buf: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: Self.maxRequest + 1) { [weak self] data, _, isComplete, error in
            guard let self else { c.cancel(); return }
            var buf = buf
            if let data { buf.append(data) }
            if buf.isEmpty && (isComplete || error != nil) { c.cancel(); return }   // port probe or dropped connection
            if buf.count > Self.maxRequest { self.send(c, .json(413, ["error": "too large"])); return }
            switch HTTPRequest.parse(buf) {
            case .invalid: self.send(c, .json(400, ["error": "bad request"]))
            case .done(let r): self.handler(r) { [weak self] resp in self?.send(c, resp) ?? c.cancel() }
            case .incomplete:
                if isComplete || error != nil { c.cancel() } else { self.read(c, buf) }
            }
        }
    }

    private func send(_ c: NWConnection, _ r: HTTPResponse) {
        c.send(content: r.serialized(), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
    }
}
