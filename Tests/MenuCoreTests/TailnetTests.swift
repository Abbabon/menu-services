import Testing
import Foundation
@testable import MenuCore

/// Records CLI calls; `serve` fails while `failServe` is set.
private final class FakeCLI: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    var failServe = false
    var failOff = false
    var offMessage = "tailscaled not running"
    var failStatus = false
    var status = #"{"BackendState": "Running", "Self": {"DNSName": "mac.example.ts.net."}}"#
    var serveStatus = "null"  // `serve status --json`
    var calls: [String] { lock.withLock { _calls } }
    func reset() { lock.withLock { _calls = [] } }

    var runner: Tailnet.Runner {
        { args, _ in
            self.lock.withLock { self._calls.append(args.joined(separator: " ")) }
            if args.first == "status" { return self.failStatus ? (1, "no daemon") : (0, self.status) }
            if args.starts(with: ["serve", "status"]) { return (0, self.serveStatus) }
            if args.last == "off" && self.failOff { return (1, self.offMessage) }
            if args.contains("--bg") && self.failServe {
                return (1, "Serve is not enabled on your tailnet.\nTo enable, visit:\n\n  https://login.tailscale.com/f/serve?node=x\n")
            }
            return (0, "")
        }
    }
}

private let serve8791 = "serve --bg --yes --https=8791 http://127.0.0.1:8791"
private let off8791 = "serve --https=8791 off"

@Test func serveFollowsWantedStateWithoutDuplicates() {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    t.set("chess", port: 8791)
    t.set("chess", port: 8791)  // restart / crash relaunch / periodic reconcile: no CLI call
    t.wait()
    #expect(cli.calls == [serve8791])
    t.set("chess", port: nil)  // pause or uninstall
    t.set("chess", port: 8791)  // resume
    t.set("chess", port: 8792)  // manifest port changed
    t.wait()
    #expect(cli.calls == [serve8791, off8791, serve8791, off8791,
                          "serve --bg --yes --https=8792 http://127.0.0.1:8792"])
    #expect(t.port("chess") == 8792)
}

@Test func startupClearThenQuitRemovesOnlyOwnPorts() {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    t.clear(ports: [8791, 9000])  // installed modules' ports; 9000 belongs to a paused module
    t.set("chess", port: 8791)
    t.set("paused", port: nil)
    t.wait()
    #expect(cli.calls == [off8791, "serve --https=9000 off", serve8791])
    cli.reset()
    t.removeAll()  // host quit
    #expect(cli.calls == [off8791])
    #expect(t.port("chess") == nil)
    t.clear(ports: [])
    t.wait()
    #expect(cli.calls == [off8791])
}

@Test func serveFailureIsReportedAndRetriedOnRequest() async {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    cli.failServe = true
    let got = NSLock()
    nonisolated(unsafe) var reported: [String] = []
    t.onError = { id, msg in got.withLock { reported.append("\(id): \(msg)") } }
    t.set("chess", port: 8791)
    t.wait()
    #expect(t.error("chess")?.contains("https://login.tailscale.com/f/serve?node=x") == true)
    #expect(got.withLock { reported.count } == 1)
    #expect(t.port("chess") == 8791)  // still wanted: off on pause/quit is harmless
    t.set("chess", port: 8791)  // no retry without asking
    t.wait()
    #expect(cli.calls == [serve8791])
    cli.failServe = false
    t.set("chess", port: 8791, retry: true)
    t.wait()
    #expect(cli.calls == [serve8791, serve8791] && t.error("chess") == nil)
    t.set("chess", port: 8791, retry: true)  // nothing failed: no-op
    t.wait()
    #expect(cli.calls.count == 2)
}

@Test func supersededFailureIsNotReported() {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    cli.failServe = true
    nonisolated(unsafe) var reported = 0
    t.onError = { _, _ in reported += 1 }  // runs on the serial queue
    t.set("chess", port: 8791)
    t.set("chess", port: nil)  // paused before the serve finished
    t.wait()
    #expect(reported == 0 && t.error("chess") == nil)
    #expect(cli.calls == [serve8791, off8791])
}

@Test func dnsNameAndURL() throws {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    #expect(try t.dnsName() == "mac.example.ts.net")
    #expect(t.url(port: 8791) == "https://mac.example.ts.net:8791")
    #expect(t.url(port: 1) == "https://mac.example.ts.net:1")
    #expect(cli.calls.filter { $0 == "status --json" }.count == 2)  // dnsName() + first url(); then cached

    cli.status = #"{"BackendState": "NeedsLogin", "Self": {"DNSName": ""}}"#
    #expect(throws: TailnetError.self) { try t.dnsName() }
    let down = Tailnet(run: { _, _ in (1, "failed to connect to local Tailscale daemon") })
    #expect(down.url(port: 8791) == nil)
    let missing = Tailnet(run: { _, _ in nil })
    #expect((try? missing.dnsName()) == nil)
    missing.set("x", port: 8791)
    missing.wait()
    #expect(missing.error("x") == "tailscale CLI not found")
}

@Test func findCLIPrefersPATH() throws {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    let exe = d.appendingPathComponent("tailscale")
    try "#!/bin/sh\n".write(to: exe, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exe.path)
    #expect(Tailnet.findCLI(env: ["PATH": "/nonexistent:\(d.path)"]) == exe.path)
}

@Test func failedServeIsRetriedWithBackoff() {
    let cli = FakeCLI()
    let clock = NSLock()
    nonisolated(unsafe) var t = Date(timeIntervalSince1970: 1_000_000)
    let t0 = t
    let tn = Tailnet(run: cli.runner, now: { clock.withLock { t } })
    func at(_ s: Double) { clock.withLock { t = t0.addingTimeInterval(s) }; tn.retryFailed(); tn.wait() }
    let serve8700 = "serve --bg --yes --https=8700 http://127.0.0.1:8700"
    cli.failServe = true
    tn.set("_homepage", port: 8700)
    tn.wait()
    #expect(cli.calls == [serve8700])
    at(9); #expect(cli.calls.count == 1)
    at(10); #expect(cli.calls.count == 2)
    at(29); #expect(cli.calls.count == 2)
    at(30); #expect(cli.calls.count == 3)
    cli.failServe = false
    at(70); #expect(cli.calls.count == 4 && tn.error("_homepage") == nil)
    at(1000); #expect(cli.calls.count == 4)

    cli.failServe = true
    tn.set("x", port: 8701)
    tn.wait()
    tn.set("x", port: nil)
    at(5000)
    #expect(cli.calls.filter { $0.contains("--bg") && $0.contains("8701") }.count == 1)  // superseded: no retry
}

@Test func lateTailscaleGivesNilToURLTransitionOnce() {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    cli.failServe = true
    t.set("chess", port: 8791)
    t.wait()
    #expect(!needsTailnetURL(have: nil, served: t.port("chess") != nil, error: t.error("chess")))  // serve failed
    cli.failServe = false
    t.set("chess", port: 8791, retry: true)
    t.wait()
    #expect(needsTailnetURL(have: nil, served: t.port("chess") != nil, error: t.error("chess")))
    #expect(t.url(port: 8791) == "https://mac.example.ts.net:8791")
    #expect(!needsTailnetURL(have: "https://x", served: true, error: nil))  // after the restart: no loop
}

@Test func failedStartupClearIsRetriedUnlessServedMeanwhile() {
    let cli = FakeCLI()
    let clock = NSLock()
    nonisolated(unsafe) var t = Date(timeIntervalSince1970: 1_000_000)
    let t0 = t
    let tn = Tailnet(run: cli.runner, now: { clock.withLock { t } })
    func at(_ s: Double) { clock.withLock { t = t0.addingTimeInterval(s) }; tn.retryFailed(); tn.wait() }
    cli.failOff = true
    tn.clear(ports: [8791, 8792])
    tn.wait()
    #expect(cli.calls == [off8791, "serve --https=8792 off"])
    tn.set("other", port: 8792)  // served since: its serve replaces the stale entry
    tn.wait()
    cli.reset()
    cli.failOff = false
    at(10)
    #expect(cli.calls == [off8791])
    cli.reset()
    at(1000)  // cleared: no more attempts
    #expect(cli.calls.isEmpty)
}

@Test func failedNameLookupIsCachedFor30Seconds() {
    let cli = FakeCLI()
    let clock = NSLock()
    nonisolated(unsafe) var t = Date(timeIntervalSince1970: 1_000_000)
    let t0 = t
    let tn = Tailnet(run: cli.runner, now: { clock.withLock { t } })
    cli.failStatus = true
    #expect(tn.url(port: 1) == nil && tn.url(port: 2) == nil)
    #expect(cli.calls.count == 1)
    clock.withLock { t = t0.addingTimeInterval(29) }
    #expect(tn.url(port: 1) == nil && cli.calls.count == 1)
    clock.withLock { t = t0.addingTimeInterval(30) }
    cli.failStatus = false
    #expect(tn.url(port: 1) == "https://mac.example.ts.net:1" && cli.calls.count == 2)
}

@Test func offOnUnservedPortIsNotRetried() {
    let cli = FakeCLI()
    let clock = NSLock()
    nonisolated(unsafe) var t = Date(timeIntervalSince1970: 1_000_000)
    let t0 = t
    let tn = Tailnet(run: cli.runner, now: { clock.withLock { t } })
    cli.failOff = true
    cli.offMessage = "error: failed to remove web serve: handler does not exist"
    tn.clear(ports: [8791])
    tn.wait()
    cli.reset()
    clock.withLock { t = t0.addingTimeInterval(1000) }
    tn.retryFailed(); tn.wait()
    #expect(cli.calls.isEmpty)
}

@Test func healReservesEntriesRemovedBehindOurBack() {
    let cli = FakeCLI(), t = Tailnet(run: cli.runner)
    t.heal()  // nothing served: no status call
    t.wait()
    #expect(cli.calls.isEmpty)
    t.set("chess", port: 8791)
    t.set("_homepage", port: 8700)
    t.wait()
    cli.failServe = true
    t.set("broken", port: 8792)  // failed: left to retryFailed()'s backoff
    t.wait()
    cli.failServe = false
    cli.reset()
    cli.serveStatus = #"{"TCP": {"8700": {"HTTPS": true}}, "Web": {}}"#  // 8791 removed by someone else
    t.heal()
    t.wait()
    #expect(cli.calls == ["serve status --json", serve8791])
    cli.reset()
    cli.serveStatus = #"{"TCP": {"8700": {"HTTPS": true}, "8791": {"HTTPS": true}}}"#
    t.heal()
    t.wait()
    #expect(cli.calls == ["serve status --json"])  // all there: no CLI writes
    cli.reset()
    cli.serveStatus = "not json"  // unreadable: don't guess
    t.heal()
    t.wait()
    #expect(cli.calls == ["serve status --json"])
}

@Test func guiFailedToStartWithExitZeroIsAFailure() {
    let msg = "The Tailscale GUI failed to start: The operation couldn't be completed."
    #expect(Tailnet.checked(0, msg).code == 1)
    #expect(Tailnet.checked(0, "{}").code == 0)
    let t = Tailnet(run: { _, _ in Tailnet.checked(0, msg) })
    t.set("x", port: 8791)
    t.wait()
    #expect(t.error("x")?.contains("GUI failed to start") == true)
    #expect((try? t.dnsName()) == nil)
}
