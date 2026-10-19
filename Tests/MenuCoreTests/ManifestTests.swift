import Testing
import Foundation
@testable import MenuCore

private func tmpDir() -> URL {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    return d.resolvingSymlinksInPath()
}

private func write(_ toml: String, in dir: URL, name: String = "a.menu-module.toml") -> URL {
    let u = dir.appendingPathComponent(name)
    try! toml.write(to: u, atomically: true, encoding: .utf8)
    return u
}

private let base = """
contract = 1
id = "voice"
name = "Voice Notes"
icon = "waveform"
run = [".venv/bin/vox", "watch"]
"""

private func failure(_ toml: String) -> String? {
    let u = write(toml, in: tmpDir())
    do { _ = try Manifest.load(u); return nil } catch let e as ManifestError { return e.description } catch { return "other \(error)" }
}

@Test func validManifestParses() throws {
    let dir = tmpDir()
    let u = write(base + """

    cwd = "."
    env = { FOO = "bar" }
    stale_after_sec = 30
    [[actions]]
    title = "Go"
    signal = "USR1"
    [[actions]]
    title = "Run"
    exec = ["tool", "x"]
    [[actions]]
    title = "Cfg"
    open = "https://example.com"
    """, in: dir)
    let m = try Manifest.load(u)
    #expect(m.id == "voice" && m.name == "Voice Notes" && m.icon == "waveform")
    #expect(m.run == [dir.path + "/.venv/bin/vox", "watch"])
    #expect(m.cwd.path == dir.path)
    #expect(m.env == ["FOO": "bar"])
    #expect(m.staleAfter == 30)
    #expect(m.actions.map(\.title) == ["Go", "Run", "Cfg"])
    guard case .signal(_, let s) = m.actions[0] else { Issue.record("not signal"); return }
    #expect(s == SIGUSR1)
    guard case .exec(_, let e) = m.actions[1] else { Issue.record("not exec"); return }
    #expect(e == ["tool", "x"])
    #expect(m.file.path == u.path)
}

@Test func symlinkResolvesAgainstRealDir() throws {
    let real = tmpDir(), other = tmpDir()
    let u = write(base + "\ncwd = \"sub\"\n", in: real)
    let link = other.appendingPathComponent("voice.menu-module.toml")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: u)
    let m = try Manifest.load(link)
    #expect(m.run[0] == real.path + "/.venv/bin/vox")
    #expect(m.cwd.path == real.path + "/sub")
    #expect(m.file.path == u.path)
}

@Test func rejectsBadManifests() {
    #expect(failure(base.replacingOccurrences(of: "contract = 1", with: "contract = 2"))?.contains("contract") == true)
    #expect(failure(base.replacingOccurrences(of: "voice", with: "Voice!"))?.contains("id") == true)
    #expect(failure(base.replacingOccurrences(of: #"[".venv/bin/vox", "watch"]"#, with: "[]"))?.contains("run") == true)
    #expect(failure(base + "\n[[actions]]\ntitle=\"x\"\nsignal=\"USR1\"\nopen=\"/a\"\n")?.contains("action") == true)
    #expect(failure(base + "\n[[actions]]\ntitle=\"x\"\n")?.contains("action") == true)
    #expect(failure(base + "\n[[actions]]\ntitle=\"x\"\nsignal=\"BOGUS\"\n")?.contains("BOGUS") == true)
}

@Test func openExpandsTildeAndDefaultsStale() throws {
    let m = try Manifest.load(write(base + "\n[[actions]]\ntitle=\"c\"\nopen=\"~/x.toml\"\n", in: tmpDir()))
    guard case .open(_, let p) = m.actions[0] else { Issue.record("not open"); return }
    #expect(p == Paths.home() + "/x.toml")
    #expect(m.staleAfter == 120)
}

@Test func pathsDeriveFromHOME() {
    let p = Paths.current(environment: ["HOME": "/tmp/h"])
    #expect(p.configDir.path == "/tmp/h/.config/menu-services")
    #expect(p.modulesDir.path == "/tmp/h/.config/menu-services/modules")
    #expect(p.sourcesFile.path == "/tmp/h/.config/menu-services/sources.txt")
    #expect(p.stateRoot.path == "/tmp/h/.local/state/menu-services")
    #expect(p.stateDir("x").path == "/tmp/h/.local/state/menu-services/x")
}

@Test func envScalarsAreStringifiedAndOthersRejected() throws {
    let m = try Manifest.load(write(base + "\nenv = { PORT = 8791, RATIO = 1.5, DEBUG = true, S = \"x\" }\n", in: tmpDir()))
    #expect(m.env == ["PORT": "8791", "RATIO": "1.5", "DEBUG": "true", "S": "x"])
    #expect(failure(base + "\nenv = { L = [1, 2] }\n")?.contains("env.L") == true)
}

@Test func staleAfterAcceptsNumbersRejectsRest() throws {
    #expect(try Manifest.load(write(base + "\nstale_after_sec = 30\n", in: tmpDir())).staleAfter == 30)
    #expect(try Manifest.load(write(base + "\nstale_after_sec = 2.5\n", in: tmpDir())).staleAfter == 2.5)
    for bad in ["0", "-5", "\"30\"", "true", "0.0"] {
        #expect(failure(base + "\nstale_after_sec = \(bad)\n")?.contains("stale_after_sec") == true, "\(bad)")
    }
}

@Test func portAndTailnetKeys() throws {
    let plain = try Manifest.load(write(base, in: tmpDir()))
    #expect(plain.port == nil && plain.tailnet && plain.tailnetPort == nil)
    let on = try Manifest.load(write(base + "\nport = 8791\n", in: tmpDir()))
    #expect(on.port == 8791 && on.tailnetPort == 8791)
    let off = try Manifest.load(write(base + "\nport = 8791\ntailnet = false\n", in: tmpDir()))
    #expect(off.port == 8791 && off.tailnetPort == nil)
    for bad in ["0", "65536", "-1", "\"8791\"", "80.5"] {
        #expect(failure(base + "\nport = \(bad)\n")?.contains("port") == true, "\(bad)")
    }
    #expect(failure(base + "\ntailnet = \"no\"\n")?.contains("tailnet") == true)
}

@Test func homepageOpenKey() throws {
    #expect(try Manifest.load(write(base, in: tmpDir())).homepageOpen)
    let off = try Manifest.load(write(base + "\nport = 8791\nhomepage_open = false\n", in: tmpDir()))
    #expect(!off.homepageOpen && off.tailnetPort == 8791)
    #expect(failure(base + "\nhomepage_open = \"no\"\n")?.contains("homepage_open") == true)
}

@Test func port8700IsReserved() {
    #expect(failure(base + "\nport = 8700\n")?.contains("8700") == true)
}

@Test func tildeExpandsInRunExecCwdEnv() throws {
    let dir = tmpDir()
    let u = write("""
    contract = 1
    id = "t"
    name = "T"
    run = ["~/bin/node", "x.js"]
    cwd = "~/work"
    env = { PATH = "~/.local/bin:/usr/bin:~/b", HOME2 = "~", PLAIN = "a~b" }
    [[actions]]
    title = "E"
    exec = ["~/bin/tool", "~/arg"]
    """, in: dir)
    let m = try Manifest.load(u, home: "/Users/x")
    #expect(m.run == ["/Users/x/bin/node", "x.js"])
    #expect(m.cwd.path == "/Users/x/work")
    #expect(m.env == ["PATH": "/Users/x/.local/bin:/usr/bin:/Users/x/b", "HOME2": "/Users/x", "PLAIN": "a~b"])
    guard case .exec(_, let e) = m.actions[0] else { Issue.record("not exec"); return }
    #expect(e == ["/Users/x/bin/tool", "/Users/x/arg"])
}

@Test func migrateKeychainSetupFields() throws {
    let home = tmpDir(), dir = home.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let u = write(base + """

    migrate = [".env", "~/.config/vox", "data/x.json"]
    keychain = ["svc.name/some/account"]
    setup = ["./install.sh"]
    migrate_notes = ["do a thing", "do another"]
    """, in: dir)
    let m = try Manifest.load(u, home: home.path)
    #expect(m.migrate == [dir.path + "/.env", home.path + "/.config/vox", dir.path + "/data/x.json"])
    #expect(m.keychain == [.init(service: "svc.name", account: "some/account")])
    #expect(m.setup == [dir.path + "/install.sh"])
    #expect(m.migrateNotes == ["do a thing", "do another"])
    #expect(try Manifest.load(write(base, in: dir, name: "b.menu-module.toml"), home: home.path).migrate.isEmpty)
}

@Test func migrateRejectsOutsideHomeAndBadFields() {
    #expect(failure(base + "\nmigrate = [\"/etc/passwd\"]")?.contains("inside") == true)
    #expect(failure(base + "\nmigrate = [\"../../..\"]")?.contains("inside") == true)
    #expect(failure(base + "\nkeychain = [\"noslash\"]")?.contains("service/account") == true)
    #expect(failure(base + "\nsetup = []")?.contains("setup") == true)
    #expect(failure(base + "\nmigrate_notes = 3")?.contains("migrate_notes") == true)
    #expect(failure(base + "\nmigrate = 3")?.contains("migrate") == true)
}
