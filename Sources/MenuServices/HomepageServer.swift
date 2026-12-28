import AppKit
import MenuCore

private struct Ack: Encodable { let ok = true; let state: String? }

/// Loopback HTTP server behind the tailnet's :8700 entry: the phone page, `/api/state`, controls and icons.
/// Every control goes through the same `AppModel` methods the menu bar uses.
@MainActor final class HomepageServer {
    nonisolated static let port = Int(ProcessInfo.processInfo.environment["MENU_HOMEPAGE_PORT"] ?? "") ?? Ports.homepage
    nonisolated static let csp = "default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self'; frame-ancestors 'none'"

    private unowned let model: AppModel
    private let tailnet: Tailnet
    private var server: HTTPServer?
    private var lastFailure: String?
    private var icons: [String: Data] = [:]

    init(model: AppModel, tailnet: Tailnet) { self.model = model; self.tailnet = tailnet }

    /// Start the listener if it isn't up. Logs each distinct failure once; never throws into reconcile.
    func ensureRunning() {
        if let s = server {
            if s.port != nil { return }
            guard let f = s.failure else { return }   // still starting
            if f != lastFailure { lastFailure = f; log("homepage: \(f)") }
            s.stop()
        }
        let s = HTTPServer(port: Self.port) { [weak self] req, reply in
            Task.detached { reply(await self?.handle(req) ?? .json(503, ["error": "shutting down"])) }
        }
        server = s
        do { try s.start() } catch {
            let f = s.failure ?? "\(error)"
            if f != lastFailure { lastFailure = f; log("homepage: \(f)") }
        }
    }

    func stop() { server?.stop(); server = nil }

    private func log(_ s: String) { FileHandle.standardError.write(Data("menu-services: \(s)\n".utf8)) }

    // Runs off the main actor: resolving the tailnet name can block on `tailscale status`, so it happens only
    // when the loopback origins don't already match.
    private nonisolated func handle(_ r: HTTPRequest) async -> HTTPResponse {
        let port = Self.port
        var bad = Homepage.reject(r, origins: Homepage.origins(port: port, tailnetURL: nil))
        if bad != nil {
            let url = tailnet.url(port: port)
            if url != nil { bad = Homepage.reject(r, origins: Homepage.origins(port: port, tailnetURL: url)) }
        }
        if let bad { return .json(bad, ["error": "forbidden"]) }
        return await respond(r)
    }

    private func respond(_ r: HTTPRequest) -> HTTPResponse {
        switch Homepage.route(method: r.method, path: r.path) {
        case .none: return .json(404, ["error": "not found"])
        case .page:
            return HTTPResponse(status: 200, headers: ["Content-Type": "text/html; charset=utf-8",
                                                       "Content-Security-Policy": Self.csp], body: Data(homepageHTML.utf8))
        case .state:
            let rows = model.modules.map { m in
                Homepage.module(m.manifest, status: m.status, health: m.health, paused: m.paused,
                                openURL: m.tailnetURL, runs: model.runs[m.id] ?? [:])
            }
            struct State: Encodable { let modules: [HomeModule]; let accounts: [HomeAccount] }
            return .json(200, State(modules: Homepage.sorted(rows), accounts: model.shownAccounts.map {
                HomeAccount($0, model.accounts[$0]!, waiting: model.waiting(for: $0), login: model.logins[$0], failure: model.loginFailures[$0])
            }))
        case .account(let a, let c):
            switch c {
            case .login:
                guard model.signIn(a, remote: true) else { return .json(409, ["error": model.loginFailures[a] ?? "a sign-in is already running"]) }
            case .cancel: model.logins[a]?.cancel()
            case .code:
                struct Body: Decodable { let code: String }
                guard let code = (try? JSONDecoder().decode(Body.self, from: r.body))?.code, model.logins[a]?.send(code) == true
                else { return .json(400, ["error": "code not accepted; start the sign-in again"]) }
            }
            return .json(200, Ack(state: nil))
        case .icon(let id):
            guard let m = model.modules.first(where: { $0.id == id }) else { return .json(404, ["error": "no such module"]) }
            return HTTPResponse(status: 200, headers: ["Content-Type": "image/png"], body: icon(m.manifest.icon))
        case .control(let id, let c):
            let vm = model.modules.first { $0.id == id }
            struct Body: Decodable { let title: String? }
            let title = (try? JSONDecoder().decode(Body.self, from: r.body))?.title
            if let e = Homepage.validate(c, manifest: vm?.manifest, paused: vm?.paused ?? false, title: title) {
                return .json(e.status, ["error": e.error])
            }
            switch c {
            case .pause: if vm?.paused == false { model.run(.togglePause, in: id) }
            case .resume: if vm?.paused == true { model.run(.togglePause, in: id) }
            case .restart: model.run(.restart, in: id)
            case .action(let i):
                model.run(action: i, in: id)
                return .json(200, Ack(state: model.runs[id]?[i]?.state ?? "ok"))
            }
            return .json(200, Ack(state: nil))
        }
    }

    /// The SF Symbol as a black-on-transparent 96x96 px (48 pt) PNG, cached by symbol name.
    private func icon(_ symbol: String) -> Data {
        if let d = icons[symbol] { return d }
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)!
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 96, pixelsHigh: 96, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = NSSize(width: 48, height: 48)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let box = NSRect(x: 0, y: 0, width: 48, height: 48)
        let k = min(box.width / img.size.width, box.height / img.size.height)
        let size = NSSize(width: img.size.width * k, height: img.size.height * k)
        let r = NSRect(x: (48 - size.width) / 2, y: (48 - size.height) / 2, width: size.width, height: size.height)
        img.draw(in: r)
        NSColor.black.set()
        r.fill(using: .sourceIn)
        NSGraphicsContext.restoreGraphicsState()
        let d = rep.representation(using: .png, properties: [:]) ?? Data()
        icons[symbol] = d
        return d
    }
}
