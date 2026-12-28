import Foundation

/// The AI accounts modules use through their CLIs. The host checks them and signs in; it never stores a credential.
public enum Account: String, CaseIterable, Sendable {
    case claude, codex

    public var name: String { self == .claude ? "Claude" : "Codex" }
    var statusArgs: [String] { self == .claude ? ["auth", "status"] : ["login", "status"] }
    /// `remote`: signing in from another device. Claude always prints a link and reads a code from stdin; Codex needs its device flow.
    public func loginArgs(remote: Bool) -> [String] {
        self == .claude ? ["auth", "login"] : remote ? ["login", "--device-auth"] : ["login"]
    }

    /// Interpret the CLI's status output. Anything unexpected is `.unknown`, never `.signedOut`.
    public func parse(_ output: String, exit: Int32) -> AccountState {
        switch self {
        case .claude:
            struct S: Decodable { let loggedIn: Bool; let loginExpiresAt: String? }
            guard let a = output.firstIndex(of: "{"), let b = output.lastIndex(of: "}"), a < b,
                  let s = try? JSONDecoder().decode(S.self, from: Data(output[a...b].utf8))
            else { return .unknown("unreadable `claude auth status` (exit \(exit))") }
            return s.loggedIn ? .signedIn(expires: s.loginExpiresAt.flatMap(Self.date)) : .signedOut
        case .codex:
            let o = output.lowercased()
            if o.contains("not logged in") { return .signedOut }
            if exit == 0 && o.contains("logged in") { return .signedIn(expires: nil) }
            return .unknown("unreadable `codex login status` (exit \(exit))")
        }
    }

    static func date(_ s: String) -> Date? {
        (try? Date(s, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true)))
            ?? (try? Date(s, strategy: .iso8601))
    }

    /// Environment for the CLI: the host's own (launchd gives it a minimal PATH), cleaned, with the usual install dirs.
    static func environment(_ base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = cleaned(base)
        env["PATH"] = "\(Paths.home(base))/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        return env
    }

    /// Without variables that would move a CLI off the saved subscription login (API billing, other provider or account).
    public static func cleaned(_ env: [String: String]) -> [String: String] {
        env.filter { k, _ in
            !k.hasPrefix("ANTHROPIC_") && !k.hasPrefix("CLAUDE_CODE_USE_")
                && !["CLAUDE_CODE_OAUTH_TOKEN", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN"].contains(k)
        }
    }

    public func executable() -> String? {
        Self.environment()["PATH"]!.split(separator: ":").map { "\($0)/\(rawValue)" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Blocking; call off the main thread.
    public func check(timeout: TimeInterval = 20) -> AccountState {
        guard let bin = executable() else { return .notInstalled }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = statusArgs
        p.environment = Self.environment()
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = out
        do { try p.run() } catch { return .unknown("\(error)") }
        let pid = p.processIdentifier
        let kill = DispatchWorkItem { Darwin.kill(-pid, SIGKILL) }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: kill)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        kill.cancel()
        return parse(String(decoding: data, as: UTF8.self), exit: p.terminationStatus)
    }
}

public enum AccountState: Equatable, Sendable {
    case signedIn(expires: Date?), signedOut, unknown(String), notInstalled

    /// `menu-services <account> check`: 0 signed in, 77 signed out, 1 cannot tell.
    public var exitCode: Int32 {
        switch self {
        case .signedIn: return 0
        case .signedOut: return 77
        case .unknown, .notInstalled: return 1
        }
    }

    public var text: String {
        switch self {
        case .signedIn(let e?): return "signed in until \(e.formatted(.dateTime.day().month(.abbreviated)))"
        case .signedIn(nil): return "signed in"
        case .signedOut: return "signed out"
        case .unknown: return "status unknown"
        case .notInstalled: return "not installed"
        }
    }

    /// The expiry when it is less than `days` away.
    public func expiring(within days: Double = 3, now: Date = Date()) -> Date? {
        guard case .signedIn(let e?) = self, e.timeIntervalSince(now) < days * 86400 else { return nil }
        return e
    }
}

/// One running sign-in command. Its link and codes stay in memory: never logged, gone when it ends.
public final class AccountLogin: @unchecked Sendable {
    public let account: Account
    private let process = Process(), input = Pipe(), lock = NSLock()
    private var output = "", ended = false

    /// `changed` fires on new output, `done` once at the end with nil on success or the reason. Both on background threads.
    public init(_ account: Account, remote: Bool, timeout: TimeInterval = 900,
                changed: @escaping @Sendable () -> Void, done: @escaping @Sendable (String?) -> Void) throws {
        self.account = account
        guard let bin = account.executable() else { throw CocoaError(.fileNoSuchFile) }
        var env = Account.environment()
        if remote { env["BROWSER"] = "/usr/bin/true" }  // the person is at another device: open no tab here if the CLI honours it
        let out = Pipe()
        process.executableURL = URL(fileURLWithPath: bin)
        process.arguments = account.loginArgs(remote: remote)
        process.environment = env
        process.currentDirectoryURL = FileManager.default.temporaryDirectory
        process.standardInput = input
        process.standardOutput = out
        process.standardError = out
        // A code sent just after the CLI exits must not kill the host.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        DispatchQueue.global().async { [self] in
            while case let d = out.fileHandleForReading.availableData, !d.isEmpty {
                lock.withLock { output += String(decoding: d, as: UTF8.self) }
                changed()
            }
            process.waitUntilExit()
            lock.withLock { ended = true }
            done(process.terminationStatus == 0 ? nil : Self.reason(text))
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in self?.cancel() }
    }

    private var text: String { Self.plain(lock.withLock { output }) }
    public var url: String? { Self.url(text) }
    public var code: String? { account == .codex ? Self.code(text) : nil }

    /// Pass the code from the sign-in page to the CLI. False when it is not one printable line or the CLI is gone.
    public func send(_ code: String) -> Bool {
        let c = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard account == .claude, (1...4096).contains(c.utf8.count), c.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7f }),
              !lock.withLock({ ended }) else { return false }
        return (try? input.fileHandleForWriting.write(contentsOf: Data((c + "\n").utf8))) != nil
    }

    public func cancel() {
        if !lock.withLock({ ended }) && process.isRunning { kill(-process.processIdentifier, SIGTERM) }
    }

    static func plain(_ s: String) -> String { s.replacing(/\u{1B}\[[0-9;?]*[A-Za-z]/, with: "") }
    /// Only a link to the account's own https site is ever shown as a sign-in link.
    static func url(_ s: String) -> String? {
        s.matches(of: /https:\/\/[^\s]+/).map { String($0.output) }.first {
            guard let h = URL(string: $0)?.host() else { return false }
            return ["claude.ai", "claude.com", "anthropic.com", "openai.com"].contains { h == $0 || h.hasSuffix("." + $0) }
        }
    }
    static func code(_ s: String) -> String? { s.firstMatch(of: /\b[A-Z0-9]{4,5}-[A-Z0-9]{4,6}\b/).map { String($0.output) } }
    static func reason(_ s: String) -> String {
        let line = s.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.last { !$0.isEmpty } ?? ""
        let r = line.components(separatedBy: "prompted > ").last ?? line
        return r.isEmpty || r.contains("https://") || code(r) != nil ? "sign-in did not finish" : String(r.prefix(200))
    }
}
