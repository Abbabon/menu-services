import Testing
import Foundation
@testable import MenuCore

private let fixture = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("fixtures/testmod/test.menu-module.toml")

private final class Env {
    let suite = UUID().uuidString
    let defaults: UserDefaults
    let paths: Paths
    init() {
        defaults = UserDefaults(suiteName: suite)!
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        paths = Paths.current(environment: ["HOME": home.path])
    }
    deinit { defaults.removePersistentDomain(forName: suite) }
    func sup(_ m: Manifest, restartDelay: TimeInterval = 10, killGrace: TimeInterval = 10) -> Supervisor {
        Supervisor(manifest: m, paths: paths, defaults: defaults, restartDelay: restartDelay, killGrace: killGrace)
    }
}

private func shell(_ script: String) -> Manifest {
    Manifest(id: "sh-\(UUID().uuidString.prefix(8).lowercased())", name: "sh", icon: "x", run: ["sh", "-c", script],
             cwd: URL(fileURLWithPath: "/"), env: [:], staleAfter: 10, actions: [], file: fixture)
}

private func waitUntil(_ timeout: TimeInterval, _ cond: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return true }
        try? await Task.sleep(for: .milliseconds(100))
    }
    return cond()
}

private func alive(_ pid: Int32) -> Bool { kill(pid, 0) == 0 }

@Test func startWritesStatusAndStopLeavesNoProcess() async throws {
    let e = Env()
    let s = e.sup(try Manifest.load(fixture))
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(5) { s.readStatus() != nil })
    let st = try #require(s.readStatus())
    #expect(st.headline == "fixture alive" && st.notify.first?.id == "hello")
    let pid = try #require(s.pid)
    s.stop()
    #expect(await waitUntil(3) { !alive(pid) })
    #expect(!s.isRunning)
}

@Test func crashRestartsAfterTenSecondsNotSooner() async throws {
    let e = Env()
    let s = e.sup(try Manifest.load(fixture))  // real 10 s default
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(5) { s.isRunning && s.readStatus() != nil })
    let pid = try #require(s.pid)
    s.signal(SIGUSR1)
    #expect(await waitUntil(3) { !s.isRunning })
    let crashedAt = Date()
    #expect(!(await waitUntil(8.5) { s.isRunning }))  // not sooner
    #expect(await waitUntil(4) { s.isRunning })
    #expect(Date().timeIntervalSince(crashedAt) >= 9.5)
    #expect(s.pid != pid)
}

@Test func instantlyExitingWorkerIsThrottledAndLogged() async throws {
    let e = Env()
    let m = shell("echo started; exit 1")
    let s = e.sup(m, restartDelay: 1)
    defer { s.stop() }
    s.start()
    try await Task.sleep(for: .milliseconds(3500))
    s.stop()
    let log = try String(contentsOf: e.paths.stateDir(m.id).appendingPathComponent("worker.log"), encoding: .utf8)
    let n = log.components(separatedBy: "started").count - 1
    #expect(n >= 2 && n <= 4)
}

@Test func stopKillsWorkerThatIgnoresTerm() async throws {
    let e = Env()
    let s = e.sup(shell("trap '' TERM; echo up; while :; do sleep 0.2; done"), killGrace: 1)
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(3) { s.isRunning })
    let pid = try #require(s.pid)
    try await Task.sleep(for: .milliseconds(300))
    s.stop()
    #expect(alive(pid))  // TERM ignored
    #expect(await waitUntil(3) { !alive(pid) })
}

@Test func envAndLogTruncation() async throws {
    let e = Env()
    let m = shell(#"echo "id=$MENU_MODULE_ID file=$MENU_STATUS_FILE""#)
    let dir = e.paths.stateDir(m.id)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let log = dir.appendingPathComponent("worker.log")
    try Data(repeating: UInt8(ascii: "a"), count: 6_000_000).write(to: log)
    let s = e.sup(m)
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(3) { (try? String(contentsOf: log, encoding: .utf8))?.contains("id=") == true })
    s.stop()
    let text = try String(contentsOf: log, encoding: .utf8)
    #expect(text.contains("id=\(m.id) file=\(dir.appendingPathComponent("status.json").path)"))
    #expect(text.utf8.count <= 5 * 1024 * 1024 + 200 && text.hasPrefix("a"))
}

@Test func pausePersistsAndPreventsStart() async throws {
    let e = Env()
    let m = try Manifest.load(fixture)
    let s1 = e.sup(m)
    s1.start()
    #expect(await waitUntil(3) { s1.isRunning })
    let pid = try #require(s1.pid)
    s1.isPaused = true
    #expect(await waitUntil(3) { !alive(pid) })
    let s2 = e.sup(m)
    defer { s1.stop(); s2.stop() }
    #expect(s2.isPaused)
    s2.start()
    try await Task.sleep(for: .milliseconds(300))
    #expect(!s2.isRunning)
    s2.isPaused = false
    #expect(await waitUntil(3) { s2.isRunning })
}

// MARK: - Task 5 rulings

private func shellWithID(_ script: String, id: String) -> Manifest {
    Manifest(id: id, name: "sh", icon: "x", run: ["sh", "-c", script],
             cwd: URL(fileURLWithPath: "/"), env: [:], staleAfter: 10, actions: [], file: fixture)
}

private let ignoresTerm = "trap '' TERM; echo up; while :; do sleep 0.2; done"
private let slowExit = "trap 'sleep 1; exit 0' TERM; echo up; while :; do sleep 0.2; done"

@Test func stopWaitKillsTermIgnoringWorkerBeforeReturning() async throws {
    let e = Env()
    let s = e.sup(shell(ignoresTerm))  // default 10 s killGrace
    s.start()
    #expect(await waitUntil(3) { s.isRunning })
    let pid = try #require(s.pid)
    try await Task.sleep(for: .milliseconds(300))
    let t = Date()
    s.stop(wait: 1)
    #expect(Date().timeIntervalSince(t) < 2)
    #expect(!alive(pid))
}

@Test func stopAllWaitsInParallel() async throws {
    let e = Env()
    let ss = (0..<3).map { _ in e.sup(shell(ignoresTerm)) }
    ss.forEach { $0.start() }
    #expect(await waitUntil(3) { ss.allSatisfy(\.isRunning) })
    let pids = ss.compactMap(\.pid)
    try await Task.sleep(for: .milliseconds(300))
    let t = Date()
    Supervisor.stopAll(ss, wait: 1)
    #expect(Date().timeIntervalSince(t) < 2)  // not 3 × grace
    #expect(pids.count == 3 && pids.allSatisfy { !alive($0) })
}

@Test func unpauseWhileExitingRelaunchesImmediately() async throws {
    let e = Env()
    let s = e.sup(shell(slowExit))  // default 10 s crash delay
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(3) { s.isRunning })
    let pid = try #require(s.pid)
    try await Task.sleep(for: .milliseconds(300))
    s.isPaused = true
    s.isPaused = false  // old process still exiting
    #expect(await waitUntil(4) { s.isRunning && s.pid != pid })
}

@Test func stopThenStartWhileExitingRelaunchesImmediately() async throws {
    let e = Env()
    let s = e.sup(shell(slowExit))
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(3) { s.isRunning })
    let pid = try #require(s.pid)
    try await Task.sleep(for: .milliseconds(300))
    s.stop()
    s.start()
    #expect(await waitUntil(4) { s.isRunning && s.pid != pid })
}

@Test func healthIsStoppedWhenNotWanted() async throws {
    let e = Env()
    let s = e.sup(try Manifest.load(fixture))
    defer { s.stop() }
    #expect(!s.isWanted && s.health() == .stopped)
    s.start()
    #expect(s.isWanted)
    #expect(await waitUntil(5) { s.health() == .ok })
    s.stop()
    #expect(await waitUntil(3) { !s.isRunning })
    #expect(s.health() == .stopped)
    s.isPaused = true
    #expect(s.health() == .paused)
    s.isPaused = false
}

@Test func restartWithNewManifestRunsNewCommand() async throws {
    let e = Env()
    let id = "swap-\(UUID().uuidString.prefix(8).lowercased())"
    let s = e.sup(shellWithID("echo one; while :; do sleep 0.2; done", id: id))
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(3) { s.isRunning })
    s.restart(with: shellWithID("echo two; while :; do sleep 0.2; done", id: id))
    #expect(s.manifest.run.last?.contains("two") == true)
    let log = e.paths.stateDir(id).appendingPathComponent("worker.log")
    #expect(await waitUntil(3) { (try? String(contentsOf: log, encoding: .utf8))?.contains("two") == true })
}

@Test func stopKillsGrandchildren() async throws {
    let e = Env()
    let pidFile = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    let s = e.sup(shell("sleep 300 & echo $! > \(pidFile); wait"))
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(5) { FileManager.default.fileExists(atPath: pidFile) })
    let leader = try #require(s.pid)
    #expect(getpgid(leader) == leader)  // worker leads its own group
    let child = try #require(Int32((try String(contentsOfFile: pidFile, encoding: .utf8)).trimmingCharacters(in: .whitespacesAndNewlines)))
    #expect(alive(child))
    s.stop(wait: 5)
    #expect(await waitUntil(3) { !alive(child) })
}

@Test func unreadableStatusIsLoggedOnce() async throws {
    let e = Env()
    let s = e.sup(shell("sleep 300"))
    defer { s.stop() }
    s.start()
    #expect(await waitUntil(5) { s.isRunning })
    try #"{"heartbeat": "now", "state": "ok"}"#.write(to: s.statusFile, atomically: true, encoding: .utf8)
    for _ in 0..<3 { #expect(s.readStatus() == nil) }
    let log = try String(contentsOf: s.logFile, encoding: .utf8)
    #expect(log.components(separatedBy: "status.json unreadable").count == 2)
}

@Test func tailnetURLReachesWorkerEnv() async throws {
    let e = Env()
    let s = e.sup(shell(#"echo "url=[$MENU_TAILNET_URL]"; sleep 300"#))
    defer { s.stop() }
    s.tailnetURL = "https://mac.ts.net:8791"
    s.start()
    #expect(await waitUntil(3) { (try? String(contentsOf: s.logFile, encoding: .utf8))?.contains("url=[https://mac.ts.net:8791]") == true })
    s.tailnetURL = nil
    s.restart()
    #expect(await waitUntil(3) { (try? String(contentsOf: s.logFile, encoding: .utf8))?.contains("url=[]") == true })
}

@Test func configurePassesMenuPort() {
    var m = shell("true")
    m.port = 8791
    let p = Process()
    Supervisor.configure(p, argv: ["true"], manifest: m, statusFile: URL(fileURLWithPath: "/s"))
    #expect(p.environment?["MENU_PORT"] == "8791")
    setenv("MENU_PORT", "1", 1)
    defer { unsetenv("MENU_PORT") }
    m.port = nil
    let q = Process()
    Supervisor.configure(q, argv: ["true"], manifest: m, statusFile: URL(fileURLWithPath: "/s"))
    #expect(q.environment?["MENU_PORT"] == nil)
}

@Test func logIsCappedWhileRunning() async throws {
    let e = Env()
    let m = shell("while :; do echo 0123456789012345678901234567890123456789; sleep 0.05; done")
    let s = Supervisor(manifest: m, paths: e.paths, defaults: e.defaults, logCap: 2000, logCheck: 0.2)
    defer { s.stop() }
    s.start()
    let log = e.paths.stateDir(m.id).appendingPathComponent("worker.log")
    func size() -> Int { (try? Data(contentsOf: log).count) ?? 0 }
    #expect(await waitUntil(3) { size() > 1000 })
    try await Task.sleep(for: .seconds(2))
    let text = try String(contentsOf: log, encoding: .utf8)
    #expect(text.utf8.count < 2600 && !text.contains("\0"))  // capped, no sparse hole from a stale offset
}
