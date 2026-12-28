import Foundation

/// Owns one worker process: start/stop/restart, crash restart, pause, log, status.
///
/// Threading: every public member may be called from any thread (the app calls from the main actor).
/// All mutable state is guarded by `lock`; the Process termination handler and the delayed
/// restart/kill timers run on background queues and take the same lock. Nothing blocks on the
/// worker: `stop()` sends SIGTERM and returns, SIGKILL follows after `killGrace` if still alive.
/// The one exception is `stop(wait:)` / `stopAll(_:wait:)`, which block until the worker is dead (host quit).
public final class Supervisor: @unchecked Sendable {
    public var manifest: Manifest { lock.withLock { _manifest } }
    public let statusFile, logFile: URL
    let stateDir: URL
    let id: String  // fixed for the supervisor's life; restart(with:) keeps it
    let defaults: UserDefaults
    let restartDelay, killGrace: TimeInterval
    let logCap: Int, logCheck: TimeInterval

    private let lock = NSLock()
    private var process: Process?
    private var wanted = false        // start() called and not stopped
    private var _manifest: Manifest
    private var stopping = false      // current process was terminated on purpose: relaunch at once if still wanted
    private var generation = 0        // bumps cancel pending crash restarts
    private var _startedAt = Date()
    private var lastStatusError: String?
    private var _tailnetURL: String?

    public init(manifest: Manifest, paths: Paths, defaults: UserDefaults = .standard,
                restartDelay: TimeInterval = 10, killGrace: TimeInterval = 10,
                logCap: Int = 5 * 1024 * 1024, logCheck: TimeInterval = 60) {
        self.logCap = logCap; self.logCheck = logCheck
        _manifest = manifest
        id = manifest.id
        stateDir = paths.stateDir(manifest.id)
        statusFile = stateDir.appendingPathComponent("status.json")
        logFile = stateDir.appendingPathComponent("worker.log")
        self.defaults = defaults
        self.restartDelay = restartDelay
        self.killGrace = killGrace
    }

    deinit { if let p = process { terminate(p) } }

    private var pauseKey: String { "paused.\(id)" }

    public var isRunning: Bool { lock.withLock { process?.isRunning ?? false } }
    public var pid: Int32? { lock.withLock { process.map(\.processIdentifier) } }
    public var startedAt: Date { lock.withLock { _startedAt } }

    /// Passed to the worker as `MENU_TAILNET_URL` from its next launch on.
    public var tailnetURL: String? {
        get { lock.withLock { _tailnetURL } }
        set { lock.withLock { _tailnetURL = newValue } }
    }

    /// Append a host message to the worker log.
    public func log(_ s: String) { lock.withLock { appendLog(s) } }

    /// `start()` was called and not undone by `stop()`.
    public var isWanted: Bool { lock.withLock { wanted } }

    /// Like the free `health(...)`, but `.stopped` for a supervisor that is neither wanted nor paused.
    public func health(now: Date = Date()) -> Health {
        let (running, wanted, started) = lock.withLock { (process?.isRunning ?? false, wanted, _startedAt) }
        let paused = isPaused
        if !wanted && !paused && !running { return .stopped }
        return MenuCore.health(status: readStatus(), running: running, paused: paused, startedAt: started, now: now,
                               staleAfter: manifest.staleAfter)
    }

    public var isPaused: Bool {
        get { defaults.bool(forKey: pauseKey) }
        set {
            defaults.set(newValue, forKey: pauseKey)
            lock.withLock {
                generation += 1
                if newValue { if let p = process { terminate(p) } }
                else if wanted && process == nil { launch() }
            }
        }
    }

    public func start() {
        lock.withLock {
            wanted = true
            if process == nil && !isPaused { launch() }
        }
    }

    public func stop() {
        lock.withLock {
            wanted = false; generation += 1
            if let p = process { terminate(p) }
        }
    }

    /// Blocking stop: TERM, wait up to `grace`, then SIGKILL and wait for the exit. For host quit.
    public func stop(wait grace: TimeInterval) {
        stop()
        guard let p = lock.withLock({ process }) else { return }
        let pid = p.processIdentifier
        let end = Date().addingTimeInterval(grace)
        while p.isRunning && Date() < end { usleep(50_000) }
        if p.isRunning { kill(-pid, SIGKILL) }  // whole group
        let hard = Date().addingTimeInterval(2)
        while p.isRunning && Date() < hard { usleep(10_000) }
    }

    /// `stop(wait:)` on all supervisors in parallel, so quitting takes at most about one grace period.
    public static func stopAll(_ sups: [Supervisor], wait grace: TimeInterval) {
        DispatchQueue.concurrentPerform(iterations: sups.count) { sups[$0].stop(wait: grace) }
    }

    public func restart() {
        lock.withLock {
            wanted = true; generation += 1
            if let p = process { terminate(p) } else if !isPaused { launch() }
        }
    }

    /// Restart with a changed manifest (same id). The new worker starts once the old one has exited.
    public func restart(with m: Manifest) {
        precondition(m.id == id, "restart(with:) must keep the module id")
        lock.withLock { _manifest = m }
        restart()
    }

    public func signal(_ sig: Int32) {
        lock.withLock { if let p = process, p.isRunning { kill(p.processIdentifier, sig) } }
    }

    public func readStatus() -> ModuleStatus? {
        guard let data = try? Data(contentsOf: statusFile) else { return nil }
        do {
            let st = try JSONDecoder().decode(ModuleStatus.self, from: data)
            let msg = st.dropped.isEmpty ? nil : "menu-services: status.json: dropped invalid entries: \(st.dropped.joined(separator: "; "))\n"
            lock.withLock {
                if lastStatusError != msg { lastStatusError = msg; if let msg { appendLog(msg) } }
            }
            return st
        } catch {
            let msg = "menu-services: status.json unreadable: \(error)\n"
            lock.withLock {
                if lastStatusError != msg { lastStatusError = msg; appendLog(msg) }  // once per distinct error, not per poll
            }
            return nil
        }
    }

    // MARK: - private (callers hold `lock`)

    private func launch() {
        let fm = FileManager.default
        try? fm.createDirectory(at: stateDir, withIntermediateDirectories: true)
        try? fm.removeItem(at: statusFile)  // a leftover file from the last run must not look alive
        truncateLog()
        if !fm.fileExists(atPath: logFile.path) { fm.createFile(atPath: logFile.path, contents: nil) }
        _startedAt = Date()

        let p = Process()
        let run = _manifest.run
        Self.configure(p, argv: run, manifest: _manifest, statusFile: statusFile, tailnetURL: _tailnetURL)
        p.standardInput = FileHandle.nullDevice
        // O_APPEND: the child always writes at the current end, so trimLog() can shrink the file under it.
        let fd = open(logFile.path, O_WRONLY | O_APPEND)
        if fd >= 0 {
            let log = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            p.standardOutput = log
            p.standardError = log
        }
        p.terminationHandler = { [weak self] p in self?.exited(p) }
        do {
            try p.run()
            process = p
            stopping = false
            watchLog(p)
        } catch {
            appendLog("menu-services: cannot start \(run.joined(separator: " ")): \(error)\n")
            scheduleRestart()
        }
        try? (p.standardOutput as? FileHandle)?.close()  // child holds its own copy
    }

    private func exited(_ p: Process) {
        lock.withLock {
            guard process === p else { return }
            process = nil
            if stopping { stopping = false; if wanted && !isPaused { launch() }; return }  // not a crash
            scheduleRestart()
        }
    }

    private func scheduleRestart() {
        guard wanted && !isPaused else { return }
        let gen = generation
        DispatchQueue.global().asyncAfter(deadline: .now() + restartDelay) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                if self.generation == gen && self.wanted && !self.isPaused && self.process == nil { self.launch() }
            }
        }
    }

    private func terminate(_ p: Process) {
        stopping = true
        guard p.isRunning else { return }
        // Workers lead their own process group (Process/posix_spawn setpgid; see test), so signal the whole group.
        kill(-p.processIdentifier, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
            if p.isRunning { kill(-p.processIdentifier, SIGKILL) }
        }
    }

    /// Executable, arguments, cwd and environment for running `argv` on behalf of a module
    /// (worker or `exec` action): a `/` in argv[0] runs it directly, a bare name goes through PATH.
    public static func configure(_ p: Process, argv: [String], manifest: Manifest, statusFile: URL,
                                 tailnetURL: String? = nil) {
        if argv[0].contains("/") {
            p.executableURL = URL(fileURLWithPath: argv[0])
            p.arguments = Array(argv.dropFirst())
        } else {
            p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            p.arguments = argv
        }
        p.currentDirectoryURL = manifest.cwd
        var env = Account.cleaned(ProcessInfo.processInfo.environment).merging(manifest.env) { $1 }
        env["MENU_MODULE_ID"] = manifest.id
        env["MENU_STATUS_FILE"] = statusFile.path
        env["MENU_PORT"] = manifest.port.map(String.init)  // nil removes one inherited from the host
        env["MENU_TAILNET_URL"] = tailnetURL  // nil removes one inherited from the host
        p.environment = env
    }

    /// While `p` runs, re-trim the log every `logCheck` seconds.
    /// ponytail: the cap can be exceeded by up to one interval of output, and bytes written during a trim are lost;
    /// rotate to a second file if that ever matters.
    private func watchLog(_ p: Process) {
        DispatchQueue.global().asyncAfter(deadline: .now() + logCheck) { [weak self] in
            guard let self else { return }
            self.lock.withLock {
                guard self.process === p, p.isRunning else { return }
                self.truncateLog()
                self.watchLog(p)
            }
        }
    }

    /// Keep the last `logCap` bytes, in place (same inode, so a running worker's open handle stays valid).
    private func truncateLog() {
        guard let h = try? FileHandle(forUpdating: logFile) else { return }
        defer { try? h.close() }
        guard let size = try? h.seekToEnd(), size > UInt64(logCap) else { return }
        try? h.seek(toOffset: size - UInt64(logCap))
        guard let tail = try? h.readToEnd() else { return }
        try? h.truncate(atOffset: 0)
        try? h.seek(toOffset: 0)
        try? h.write(contentsOf: tail)
    }

    private func appendLog(_ s: String) {
        guard let h = FileHandle(forWritingAtPath: logFile.path) else { return }
        h.seekToEndOfFile(); h.write(Data(s.utf8)); try? h.close()
    }
}
