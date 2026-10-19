import Foundation

/// Moving modules to another Mac: `export` writes one zip (repo refs, secrets, state, instructions), `import` replays it.
public enum Migrate {
    public struct Fail: Error, CustomStringConvertible { public let description: String }

    struct Repo: Codable { var path: String; var remote, branch: String?; var sha: String }  // path is HOME-relative
    struct Key: Codable { var service, account, file: String }
    struct Mod: Codable {
        var id, manifest: String         // manifest: path relative to the repo root
        var repo: Repo
        var restore: [String]            // HOME-relative files/dirs stored under files/
        var keychain: [Key]
        var port: Int?                   // host-assigned port (portless modules only)
    }
    struct Pack: Codable { var created, fromHost, home: String; var menuServices: Repo; var modules: [Mod]; var warnings: [String] }

    public static let hostLabel = "com.abbabon.menu-services"
    static let skipState: Set<String> = ["status.json", "worker.log"]
    static let sqliteExt: Set<String> = ["sqlite", "sqlite3", "db"]

    // MARK: helpers

    @discardableResult
    static func sh(_ argv: [String], cwd: URL? = nil, env: [String: String]? = nil, inherit: Bool = false) -> (status: Int32, out: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p.arguments = argv
        p.currentDirectoryURL = cwd
        if let env { p.environment = ProcessInfo.processInfo.environment.merging(env) { $1 } }
        let pipe = Pipe()
        if !inherit { p.standardOutput = pipe; p.standardError = pipe }
        do { try p.run() } catch { return (127, "\(error)") }
        let data = inherit ? Data() : pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    static func rel(_ path: String, home: String) -> String? {
        for h in [home, URL(fileURLWithPath: home).resolvingSymlinksInPath().path] where path.hasPrefix(h + "/") {
            return String(path.dropFirst(h.count + 1))
        }
        return nil
    }

    /// Ids to act on: `ids` (all of `valid` when empty) minus `except`. Unknown ids are an error naming the valid ones.
    public static func select(ids: [String], except: [String], valid: [String]) throws -> [String] {
        if let bad = (ids + except).first(where: { !valid.contains($0) }) {
            throw Fail(description: "unknown module '\(bad)'; valid: \(valid.joined(separator: ", "))")
        }
        return (ids.isEmpty ? valid : ids).filter { !except.contains($0) }
    }

    static func repoInfo(_ dir: URL, home: String) throws -> (Repo, root: URL, problems: [String]) {
        func git(_ a: [String]) -> String { sh(["git", "-C", dir.path] + a).out }
        let root = URL(fileURLWithPath: git(["rev-parse", "--show-toplevel"]))
        guard let r = rel(root.path, home: home) else { throw Fail(description: "\(dir.path) is not a git repo inside \(home)") }
        let remote = git(["config", "--get", "remote.origin.url"])
        let branch = git(["symbolic-ref", "--short", "-q", "HEAD"])
        var problems: [String] = []
        if !git(["status", "--porcelain", "-uno"]).isEmpty { problems.append("uncommitted changes to tracked files") }
        if !remote.isEmpty && !git(["log", "--oneline", "HEAD", "--not", "--remotes"]).isEmpty { problems.append("unpushed commits") }
        if remote.isEmpty { problems.append("no git remote (the new Mac cannot clone it)") }
        return (Repo(path: r, remote: remote.isEmpty ? nil : remote, branch: branch.isEmpty ? nil : branch, sha: git(["rev-parse", "HEAD"])),
                root, problems)
    }

    static func copy(_ src: URL, to dst: URL, excludeTop: Set<String> = [], exclude: [String] = []) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
        var isDir: ObjCBool = false
        fm.fileExists(atPath: src.path, isDirectory: &isDir)
        let r: (status: Int32, out: String)
        if isDir.boolValue {
            let ex = excludeTop.map { "--exclude=/\($0)" } + ["--exclude=*-wal", "--exclude=*-shm"] + exclude.map { "--exclude=\($0)" }
            r = sh(["rsync", "-a"] + ex + [src.path + "/", dst.path + "/"])
        } else { r = sh(["cp", "-p", src.path, dst.path]) }
        if r.status != 0 { throw Fail(description: "copy \(src.path): \(r.out)") }
    }

    /// Rewrites each SQLite file under `dst` from its `src` twin with `.backup`, which is consistent even with a WAL.
    static func backupSQLite(src: URL, dst: URL) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        fm.fileExists(atPath: src.path, isDirectory: &isDir)
        let pairs: [(URL, URL)] = isDir.boolValue
            ? ((try? fm.subpathsOfDirectory(atPath: dst.path)) ?? [])
                .filter { sqliteExt.contains(($0 as NSString).pathExtension) }
                .map { (src.appendingPathComponent($0), dst.appendingPathComponent($0)) }
            : (sqliteExt.contains(src.pathExtension) ? [(src, dst)] : [])
        for (s, d) in pairs {
            let r = sh(["sqlite3", s.path, ".backup '\(d.path.replacingOccurrences(of: "'", with: "''"))'"])
            if r.status != 0 { throw Fail(description: "sqlite backup \(s.path): \(r.out)") }
        }
    }

    /// Strips group/other access from everything under `url`.
    static func lockDown(_ url: URL) {
        let fm = FileManager.default
        let all = [url] + ((fm.enumerator(at: url, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL }) ?? [])
        for u in all {
            guard let a = try? fm.attributesOfItem(atPath: u.path), a[.type] as? FileAttributeType != .typeSymbolicLink,
                  let m = a[.posixPermissions] as? Int else { continue }
            try? fm.setAttributes([.posixPermissions: m & 0o700], ofItemAtPath: u.path)
        }
    }

    static func same(_ a: URL, _ b: URL) -> Bool {
        var d: ObjCBool = false
        FileManager.default.fileExists(atPath: a.path, isDirectory: &d)
        return sh(d.boolValue ? ["diff", "-rq", a.path, b.path] : ["cmp", "-s", a.path, b.path]).status == 0
    }

    static func hostPorts() -> [String: Int] {
        let r = sh(["defaults", "export", hostLabel, "-"])
        guard let d = r.out.data(using: .utf8), let p = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any]
        else { return [:] }
        return p["ports"] as? [String: Int] ?? [:]
    }

    static func realHome() -> String { getpwuid(getuid()).map { String(cString: $0.pointee.pw_dir) } ?? NSHomeDirectory() }

    // MARK: export

    public static func export(registry: Registry, home: String, out: URL, ids: [String], except: [String], force: Bool,
                              skipKeychain: Bool = false, pause: (String) -> Void, log: (String) -> Void) throws {
        let fm = FileManager.default
        let all = registry.installed().compactMap { try? $0.result.get() }
        let sel = try select(ids: ids, except: except, valid: all.map(\.id))
        guard !sel.isEmpty else { throw Fail(description: "no modules selected") }
        let mods = all.filter { sel.contains($0.id) }
        umask(0o077)

        // Where the menu-services repo is (install.sh records it). With an origin the new Mac clones it; otherwise it travels as a bundle of HEAD.
        let recorded = (try? String(contentsOf: registry.paths.configDir.appendingPathComponent("repo"), encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let selfDir = URL(fileURLWithPath: recorded ?? home + "/repos/menu-services")
        var (selfRepo, _, selfProblems) = try repoInfo(selfDir, home: home)
        selfProblems.removeAll { $0.hasPrefix("no git remote") }
        let useBundle = selfRepo.remote == nil
        if useBundle { selfProblems.removeAll { $0 == "unpushed commits" } }

        var problems: [String] = selfProblems.map { "menu-services: \($0) (the new Mac gets committed\(useBundle ? "" : " and pushed") work only)" }
        var infos: [String: (Repo, URL)] = [:]
        for m in mods {
            let (repo, root, p) = try repoInfo(m.file.deletingLastPathComponent(), home: home)
            infos[m.id] = (repo, root)
            problems += p.map { "\(m.id) (\(repo.path)): \($0)" }
        }
        if !problems.isEmpty {
            let list = problems.map { "  - \($0)" }.joined(separator: "\n")
            if !force { throw Fail(description: "refusing to export; commit and push first, or pass --force:\n\(list)") }
            log("warning (--force):\n\(list)")
        }

        for m in mods { log("pausing \(m.id)"); pause(m.id) }
        Thread.sleep(forTimeInterval: 2)  // let workers exit before state is copied

        let stage = fm.temporaryDirectory.appendingPathComponent("menu-export-\(UUID().uuidString)")
        try fm.createDirectory(at: stage, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: stage) }
        let files = stage.appendingPathComponent("files")
        let homeURL = URL(fileURLWithPath: home)

        var warnings = problems
        var seen = Set<String>()
        var packMods: [Mod] = []
        let assigned = hostPorts()
        for m in mods {
            let (repo, root) = infos[m.id]!
            var restore = m.migrate.compactMap { rel($0, home: home) } + [".local/state/menu-services/\(m.id)"]
            restore = restore.filter { seen.insert($0).inserted }
            for r in restore {
                let src = homeURL.appendingPathComponent(r), dst = files.appendingPathComponent(r)
                guard fm.fileExists(atPath: src.path) else { warnings.append("\(m.id): \(r) does not exist, skipped"); continue }
                log("copying \(r)")
                try copy(src, to: dst, excludeTop: r.hasPrefix(".local/state/menu-services/") ? skipState : [], exclude: m.migrateExclude)
                try backupSQLite(src: src, dst: dst)
            }
            var keys: [Key] = []
            if !skipKeychain {
                for (i, k) in m.keychain.enumerated() {
                    let r = sh(["security", "find-generic-password", "-s", k.service, "-a", k.account, "-w"])
                    guard r.status == 0 else { warnings.append("\(m.id): keychain \(k.service)/\(k.account) not readable: \(r.out)"); continue }
                    let f = "keychain/\(m.id)-\(i)"
                    try fm.createDirectory(at: stage.appendingPathComponent("keychain"), withIntermediateDirectories: true)
                    try r.out.write(to: stage.appendingPathComponent(f), atomically: true, encoding: .utf8)
                    keys.append(Key(service: k.service, account: k.account, file: f))
                }
            }
            let mf = m.file.path.hasPrefix(root.path + "/") ? String(m.file.path.dropFirst(root.path.count + 1)) : m.file.lastPathComponent
            packMods.append(Mod(id: m.id, manifest: mf, repo: repo, restore: restore, keychain: keys,
                                port: m.port == nil ? assigned[m.id] : nil))
        }
        lockDown(stage)

        if useBundle {
            log("bundling menu-services (no remote)")
            let b = sh(["git", "-C", selfDir.path, "bundle", "create", stage.appendingPathComponent("menu-services.bundle").path, "HEAD"])
            guard b.status == 0 else { throw Fail(description: "git bundle: \(b.out)") }
        }

        let df = ISO8601DateFormatter()
        let pack = Pack(created: df.string(from: Date()), fromHost: ProcessInfo.processInfo.hostName, home: home,
                        menuServices: selfRepo, modules: packMods, warnings: warnings)
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(pack).write(to: stage.appendingPathComponent("pack.json"))
        try instructions(pack, mods, zip: out.lastPathComponent).write(to: stage.appendingPathComponent("MIGRATION.md"), atomically: true, encoding: .utf8)

        try? fm.removeItem(at: out)
        log("zipping")
        let z = sh(["zip", "-qry", out.path, "."], cwd: stage)
        guard z.status == 0 else { throw Fail(description: "zip: \(z.out)") }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: out.path)
        log("wrote \(out.path)")
    }

    /// `path` with a leading `home` replaced by `~`, so the text does not depend on the old Mac's username.
    static func tilde(_ path: String, home: String) -> String {
        rel(path, home: home).map { "~/" + $0 } ?? path
    }

    static func instructions(_ p: Pack, _ mods: [Manifest], zip: String) -> String {
        var s = "# Moving Menu Services modules\n\nExported \(p.created) at menu-services `\(p.menuServices.sha)`. Modules: \(p.modules.map { "`\($0.id)`" }.joined(separator: ", ")).\n\n"
        s += "This zip contains secrets (tokens, keychain values, module state). Keep it private and delete it after import.\n\n"
        if !p.warnings.isEmpty {
            s += "## Warnings from export\n\n" + p.warnings.map { "- \($0)" }.joined(separator: "\n")
            s += "\n\nUncommitted or unpushed work is NOT in the clones the new Mac makes. Commit and push on the old Mac, or copy the work by hand.\n\n"
        }
        s += "## 1. Prerequisites on the new Mac\n\n"
        s += "- Xcode command line tools / Swift 6, `git`, `rsync`, `sqlite3`, `zip` (macOS ships the last three).\n"
        s += "- Homebrew, then the tools modules use: `brew install uv ffmpeg git-lfs gh`.\n"
        s += "- `gh auth login` (or SSH keys) so private GitHub repos clone.\n"
        s += "- Tailscale installed and logged in, with HTTPS certificates enabled.\n"
        s += "- `claude` (Claude Code) installed and logged in.\n"
        var tools = Set<String>()
        for m in mods {
            let dir = m.file.deletingLastPathComponent().path
            for argv in [m.run, m.setup] where !argv.isEmpty {
                let a0 = argv[0]
                if a0.hasPrefix("/") && !a0.hasPrefix(dir + "/") && !a0.hasPrefix("/usr/") && !a0.hasPrefix("/bin/") { tools.insert(a0) }
            }
        }
        for t in tools.sorted() { s += "- `\(tilde(t, home: p.home))` must exist (node via nvm, same version path).\n" }
        s += "- If a module needs Full Disk Access (see its notes below): System Settings > Privacy & Security > Full Disk Access > add `~/Applications/MenuServices.app`.\n\n"
        let noted = mods.filter { !$0.migrateNotes.isEmpty }
        if !noted.isEmpty {
            s += "## Module notes\n\nDeclared by each module's manifest (`migrate_notes`).\n\n"
            for m in noted { s += "### \(m.name) (`\(m.id)`)\n\n" + m.migrateNotes.map { "- \($0)" }.joined(separator: "\n") + "\n\n" }
        }
        s += "## 2. Bootstrap the host\n\n```sh\n"
        if let remote = p.menuServices.remote {
            s += "git clone \(remote) ~/\(p.menuServices.path)\n"
        } else {
            s += "unzip -q \(zip) -d ~/menu-export && cd ~/menu-export\ngit clone menu-services.bundle ~/\(p.menuServices.path)\n"
        }
        s += "cd ~/\(p.menuServices.path) && ./install.sh\n```\n\n"
        s += "Open a new shell (or add `~/.local/bin` to `PATH`).\n\n## 3. Import\n\n```sh\nmenu-services import <path to \(zip)>\n```\n\n"
        s += "To import only some modules: `menu-services import <zip> voice review`, or `--except id,...`. "
        s += "Import is safe to re-run: existing differing files are moved aside as `<name>.pre-import-<timestamp>`; existing repos are left alone; "
        s += "`--skip-setup` and `--skip-keychain` skip those steps.\n\n"
        s += "## 4. After import\n\n"
        s += "- The Mac's tailnet hostname changes: update phone bookmarks and any links or shortcuts that use it.\n"
        s += "- Check the homepage (`https://<this Mac>:8700/`) shows every module healthy.\n"
        s += "- Delete the zip and `~/menu-export` when done. On the old Mac the exported modules stay paused; remove them (`menu-services remove <id>`) once the new Mac works.\n"
        return s
    }

    // MARK: import

    /// Stores a generic password without putting the secret in argv: the command goes to `security -i` on stdin.
    static func addKeychain(service: String, account: String, secret: String) -> (status: Int32, out: String) {
        func q(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\"" }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["-i"]
        let inp = Pipe(), out = Pipe()
        p.standardInput = inp; p.standardOutput = out; p.standardError = out
        do { try p.run() } catch { return (127, "\(error)") }
        inp.fileHandleForWriting.write(Data("add-generic-password -U -s \(q(service)) -a \(q(account)) -w \(q(secret))\n".utf8))
        try? inp.fileHandleForWriting.close()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        // `security -i` exits 0 even when the command fails; failures print an error line.
        return (p.terminationStatus == 0 && !text.contains("security:") ? 0 : 1, text)
    }

    public static func importPack(registry: Registry, home: String, zip: URL, ids: [String], except: [String],
                                  skipSetup: Bool = false, skipKeychain: Bool = false, log: (String) -> Void) throws {
        let fm = FileManager.default
        umask(0o077)
        let tmp = fm.temporaryDirectory.appendingPathComponent("menu-import-\(UUID().uuidString)")
        try fm.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: tmp) }
        log("unpacking \(zip.lastPathComponent)")
        let u = sh(["unzip", "-q", zip.path, "-d", tmp.path])
        guard u.status == 0 else { throw Fail(description: "unzip: \(u.out)") }
        let pack = try JSONDecoder().decode(Pack.self, from: Data(contentsOf: tmp.appendingPathComponent("pack.json")))
        let sel = try select(ids: ids, except: except, valid: pack.modules.map(\.id))
        let homeURL = URL(fileURLWithPath: home)
        let stamp = { () -> String in let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"; return f.string(from: Date()) }()
        var failed: [String: String] = [:]
        func fail(_ id: String, _ why: String) { log("  FAILED \(id): \(why)"); failed[id] = failed[id] ?? why }

        var cloned = Set<String>()
        for m in pack.modules where sel.contains(m.id) {
            log("== \(m.id)")
            // 1. repo
            let dest = homeURL.appendingPathComponent(m.repo.path)
            if fm.fileExists(atPath: dest.appendingPathComponent(".git").path) {
                let head = sh(["git", "-C", dest.path, "rev-parse", "HEAD"]).out
                if head != m.repo.sha { log("  warning: \(m.repo.path) is at \(head.prefix(8)), export was at \(m.repo.sha.prefix(8)); left untouched") }
            } else if cloned.contains(m.repo.path) {
            } else if let remote = m.repo.remote {
                if fm.fileExists(atPath: dest.path), !((try? fm.contentsOfDirectory(atPath: dest.path)) ?? []).isEmpty {
                    fail(m.id, "\(dest.path) exists but is not a git repo"); continue
                }
                log("  cloning \(remote)")
                let c = sh(["git", "clone"] + (m.repo.branch.map { ["--branch", $0] } ?? []) + [remote, dest.path])
                if c.status != 0 { fail(m.id, "git clone: \(c.out)"); continue }
                cloned.insert(m.repo.path)
                let head = sh(["git", "-C", dest.path, "rev-parse", "HEAD"]).out
                if head != m.repo.sha { log("  warning: cloned \(head.prefix(8)), export was at \(m.repo.sha.prefix(8))") }
            } else { fail(m.id, "no remote recorded for \(m.repo.path)"); continue }

            // 2. files (before setup: install scripts only write config when missing)
            for r in m.restore {
                let src = tmp.appendingPathComponent("files/" + r), dst = homeURL.appendingPathComponent(r)
                guard fm.fileExists(atPath: src.path) else { continue }
                if fm.fileExists(atPath: dst.path) || (try? fm.destinationOfSymbolicLink(atPath: dst.path)) != nil {
                    if same(src, dst) { log("  unchanged \(r)"); continue }
                    let aside = dst.path + ".pre-import-" + stamp
                    do { try fm.moveItem(atPath: dst.path, toPath: aside); log("  moved existing \(r) to \(aside)") }
                    catch { fail(m.id, "cannot move aside \(dst.path): \(error)"); continue }
                }
                do { try copy(src, to: dst); lockDown(dst); log("  restored \(r)") } catch { fail(m.id, "\(error)") }
            }

            // 3. keychain
            if !skipKeychain {
                for k in m.keychain {
                    let v = ((try? String(contentsOf: tmp.appendingPathComponent(k.file), encoding: .utf8)) ?? "")
                    let r = addKeychain(service: k.service, account: k.account, secret: v)
                    if r.status == 0 { log("  keychain \(k.service)/\(k.account) restored") } else { fail(m.id, "keychain \(k.service): \(r.out)") }
                }
            }

            // 4. prerequisites, setup, install
            let file = dest.appendingPathComponent(m.manifest)
            let man: Manifest
            do { man = try Manifest.load(file, home: home) } catch { fail(m.id, "manifest: \(error)"); continue }
            let env = man.env.merging(["PATH": (man.env["PATH"] ?? "") + ":" + home + "/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]) { $1 }
            if !skipSetup && !man.setup.isEmpty {
                if let miss = missing(man.setup[0], env: env) { fail(m.id, "setup command missing: \(miss)"); continue }
                log("  setup: \(man.setup.joined(separator: " "))")
                let s = sh(man.setup, cwd: file.deletingLastPathComponent(), env: env, inherit: true)
                if s.status != 0 { fail(m.id, "setup exited \(s.status)"); continue }
            }
            do { try registry.install(file); log("  installed \(m.id)") } catch { fail(m.id, "install: \(error)"); continue }
            if let miss = missing(man.run[0], env: env) { log("  warning: run command missing: \(miss)") }
        }

        // Port assignments for portless modules, merged into the host's defaults (real user only: cfprefs ignores HOME).
        let ports = Dictionary(uniqueKeysWithValues: pack.modules.filter { sel.contains($0.id) && failed[$0.id] == nil }.compactMap { m in m.port.map { (m.id, $0) } })
        if !ports.isEmpty {
            if home == realHome() {
                let used = Set(hostPorts().values)
                for (id, p) in ports.sorted(by: { $0.key < $1.key }) where !used.contains(p) {
                    sh(["defaults", "write", hostLabel, "ports", "-dict-add", id, "-int", String(p)])
                }
            } else { log("skipped host port assignments (HOME is not the real home)") }
        }

        log(failed.isEmpty ? "done: \(sel.count) module(s) imported" : "done with failures:")
        for (id, why) in failed.sorted(by: { $0.key < $1.key }) { log("  \(id): \(why)") }
        if !failed.isEmpty { throw Fail(description: "\(failed.count) module(s) failed; fix and re-run import") }
    }

    /// Returns a description when `argv0` is not an executable file (absolute) or not on env's PATH (bare name).
    static func missing(_ argv0: String, env: [String: String]) -> String? {
        let fm = FileManager.default
        if argv0.contains("/") { return fm.isExecutableFile(atPath: argv0) ? nil : argv0 }
        let dirs = (env["PATH"] ?? "").split(separator: ":") + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":")
        return dirs.contains { fm.isExecutableFile(atPath: "\($0)/\(argv0)") } ? nil : "\(argv0) not on PATH"
    }

    // MARK: pause / resume through the running host

    /// Pauses or resumes via the homepage API (the host's own code path). Falls back to the saved flag if the host is down.
    public static func setPaused(_ id: String, _ paused: Bool) {
        let port = ProcessInfo.processInfo.environment["MENU_HOMEPAGE_PORT"] ?? String(Ports.homepage)
        let r = sh(["curl", "-sf", "-m", "5", "-X", "POST", "-H", "Content-Type: application/json", "-H", "Origin: http://127.0.0.1:\(port)",
                    "-d", "{}", "http://127.0.0.1:\(port)/api/modules/\(id)/\(paused ? "pause" : "resume")"])
        if r.status != 0 { sh(["defaults", "write", hostLabel, "paused.\(id)", "-bool", paused ? "true" : "false"]) }
    }
}
