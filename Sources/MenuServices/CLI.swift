import Foundation
import MenuCore

enum CLI {
    static let usage = """
    usage: menu-services list [--json]
           menu-services install <manifest|dir>
           menu-services remove <id>
           menu-services sources add|remove <dir>
           menu-services sources list
           menu-services scan
           menu-services pause|resume <id>
           menu-services claude|codex check      (exit 0 signed in, 77 signed out, 1 unknown)
           menu-services claude|codex login [--device]
           menu-services export [out.zip] [ids...] [--except a,b] [--force] [--skip-keychain]
           menu-services import <zip> [ids...] [--except a,b] [--skip-setup] [--skip-keychain]
    """

    struct Fail: Error { let msg: String }

    static func run(_ args: [String], paths: Paths = .current()) -> Int32 {
        if let a = args.first.flatMap(Account.init(rawValue:)) { return account(a, Array(args.dropFirst())) }
        do {
            try dispatch(args, Registry(paths: paths))
            return 0
        } catch {
            let msg = (error as? Fail)?.msg ?? "\(error)"
            FileHandle.standardError.write(Data("error: \(msg)\n".utf8))
            return 1
        }
    }

    private static func account(_ a: Account, _ args: [String]) -> Int32 {
        switch args {
        case ["check"]:
            let s = a.check()
            var line = "\(a.name): \(s.text)"
            if case .unknown(let why) = s { line += " (\(why))" }
            print(line)
            return s.exitCode
        case ["login"], ["login", "--device"]:
            guard let bin = a.executable() else { break }
            // Replace this process, so the CLI owns the terminal.
            for k in Set(ProcessInfo.processInfo.environment.keys).subtracting(Account.cleaned(ProcessInfo.processInfo.environment).keys) { unsetenv(k) }
            var argv = ([bin] + a.loginArgs(remote: args.count == 2)).map { strdup($0) } + [nil]
            execv(bin, &argv)
        default: FileHandle.standardError.write(Data("error: bad command\n\(usage)\n".utf8)); return 1
        }
        FileHandle.standardError.write(Data("error: cannot run `\(a.rawValue)`\n".utf8))
        return 1
    }

    private static func url(_ s: String) -> URL {
        URL(fileURLWithPath: (s as NSString).expandingTildeInPath).standardizedFileURL
    }

    private static func dispatch(_ a: [String], _ reg: Registry) throws {
        switch (a.first, Array(a.dropFirst())) {
        case ("list", []): list(reg, json: false)
        case ("list", ["--json"]): list(reg, json: true)
        case ("install", let r) where r.count == 1:
            for m in try reg.install(url(r[0])) { print("installed \(m.id)  \(m.file.path)") }
        case ("remove", let r) where r.count == 1:
            try reg.remove(id: r[0])
            print("removed \(r[0])")
        case ("sources", let r) where r.first == "list" && r.count == 1:
            for s in reg.sources() { print(s.path) }
        case ("sources", let r) where r.count == 2 && r[0] == "add":
            try reg.addSource(url(r[1]))
        case ("sources", let r) where r.count == 2 && r[0] == "remove":
            try reg.removeSource(url(r[1]))
        case ("pause", let r) where r.count == 1, ("resume", let r) where r.count == 1:
            Migrate.setPaused(r[0], a[0] == "pause")
            print("\(a[0])d \(r[0])")
        case ("export", let r): try export(r, reg)
        case ("import", let r): try importZip(r, reg)
        case ("scan", []):
            for f in reg.sources().flatMap({ reg.scan($0) }) { print(f.path) }
        default: throw Fail(msg: "bad command\n\(usage)")
        }
    }

    /// Splits `[path] [ids...] [--except a,b] [--flags]` into its parts.
    private static func parse(_ args: [String], flags: Set<String>) throws -> (pos: [String], except: [String], flags: Set<String>) {
        var pos: [String] = [], except: [String] = [], on = Set<String>(), i = 0
        while i < args.count {
            let a = args[i]
            if a == "--except" {
                guard i + 1 < args.count else { throw Fail(msg: "--except needs a comma-separated id list") }
                except += args[i + 1].split(separator: ",").map(String.init); i += 1
            } else if a.hasPrefix("--") {
                guard flags.contains(a) else { throw Fail(msg: "unknown option \(a)\n\(usage)") }
                on.insert(a)
            } else { pos.append(a) }
            i += 1
        }
        return (pos, except, on)
    }

    private static func export(_ args: [String], _ reg: Registry) throws {
        var (pos, except, flags) = try parse(args, flags: ["--force", "--skip-keychain"])
        let home = Paths.home()
        var out = URL(fileURLWithPath: home).appendingPathComponent("menu-services-export-\(String(ISO8601DateFormatter().string(from: Date()).prefix(10))).zip")
        if let z = pos.first(where: { $0.hasSuffix(".zip") }) { out = url(z); pos.removeAll { $0 == z } }
        do {
            let ids = try Migrate.select(ids: pos, except: except, valid: reg.installed().compactMap { try? $0.result.get().id })
            try Migrate.export(registry: reg, home: home, out: out, ids: pos, except: except, force: flags.contains("--force"),
                               skipKeychain: flags.contains("--skip-keychain"), pause: { Migrate.setPaused($0, true) }, log: { print($0) })
            print("\nExported \(ids.joined(separator: ", ")). Those modules are paused on this Mac; others keep running.")
            print("Next: copy \(out.path) to the new Mac and follow MIGRATION.md inside it (unzip -p \(out.path) MIGRATION.md).")
            print("Not migrating after all? Resume with: " + ids.map { "menu-services resume \($0)" }.joined(separator: "; "))
        } catch let e as Migrate.Fail { throw Fail(msg: e.description) }
    }

    private static func importZip(_ args: [String], _ reg: Registry) throws {
        let (pos, except, flags) = try parse(args, flags: ["--skip-setup", "--skip-keychain"])
        guard let z = pos.first else { throw Fail(msg: usage) }
        do {
            try Migrate.importPack(registry: reg, home: Paths.home(), zip: url(z), ids: Array(pos.dropFirst()), except: except,
                                   skipSetup: flags.contains("--skip-setup"), skipKeychain: flags.contains("--skip-keychain"), log: { print($0) })
        } catch let e as Migrate.Fail { throw Fail(msg: e.description) }
    }

    private static func list(_ reg: Registry, json: Bool) {
        var rows: [[String: Any]] = []
        for e in reg.installed() {
            switch e.result {
            case .success(let m): rows.append(["id": m.id, "name": m.name, "file": m.file.path, "installed": true])
            case .failure(let err):
                rows.append(["id": e.link.lastPathComponent.replacingOccurrences(of: ".menu-module.toml", with: ""),
                             "name": "", "file": e.link.resolvingSymlinksInPath().path,
                             "installed": true, "error": "\(err)"])
            }
        }
        for m in reg.available() { rows.append(["id": m.id, "name": m.name, "file": m.file.path, "installed": false]) }

        if json {
            let d = try! JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys, .withoutEscapingSlashes])
            print(String(decoding: d, as: UTF8.self))
        } else {
            for r in rows {
                let state = r["error"].map { "invalid: \($0)" } ?? (r["installed"] as! Bool ? "installed" : "available")
                print("\(r["id"]!)\t\(r["name"]!)\t\(state)\t\(r["file"]!)")
            }
        }
    }
}
