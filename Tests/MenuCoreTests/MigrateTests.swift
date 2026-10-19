import Testing
import Foundation
@testable import MenuCore

@Test func selectionAndExcept() throws {
    let valid = ["a", "b", "c"]
    #expect(try Migrate.select(ids: [], except: [], valid: valid) == valid)
    #expect(try Migrate.select(ids: [], except: ["b"], valid: valid) == ["a", "c"])
    #expect(try Migrate.select(ids: ["c", "a"], except: [], valid: valid) == ["c", "a"])
    #expect(throws: Migrate.Fail.self) { try Migrate.select(ids: ["zz"], except: [], valid: valid) }
    #expect(throws: Migrate.Fail.self) { try Migrate.select(ids: [], except: ["zz"], valid: valid) }
}

@Test func copyKeepsSQLiteConsistentAndSkipsStateFiles() throws {
    let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let src = d.appendingPathComponent("src"), dst = d.appendingPathComponent("dst")
    try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
    try "x".write(to: src.appendingPathComponent("worker.log"), atomically: true, encoding: .utf8)
    try "k".write(to: src.appendingPathComponent("keep.txt"), atomically: true, encoding: .utf8)
    #expect(Migrate.sh(["sqlite3", src.appendingPathComponent("s.sqlite").path, "create table t(x); insert into t values (7);"]).status == 0)
    try Migrate.copy(src, to: dst, excludeTop: Migrate.skipState)
    try Migrate.backupSQLite(src: src, dst: dst)
    #expect(!FileManager.default.fileExists(atPath: dst.appendingPathComponent("worker.log").path))
    #expect(FileManager.default.fileExists(atPath: dst.appendingPathComponent("keep.txt").path))
    #expect(Migrate.sh(["sqlite3", dst.appendingPathComponent("s.sqlite").path, "select x from t"]).out == "7")
    #expect(Migrate.same(src.appendingPathComponent("keep.txt"), dst.appendingPathComponent("keep.txt")))
}

@Test func instructionsAreManifestDriven() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    let toml = "contract = 1\nid = \"demo\"\nname = \"Demo\"\nrun = [\"true\"]\nmigrate_notes = [\"Sign in to the demo CLI.\"]\n"
    let f = home.appendingPathComponent("demo.menu-module.toml")
    try toml.write(to: f, atomically: true, encoding: .utf8)
    let m = try Manifest.load(f, home: home.path)
    let repo = Migrate.Repo(path: "repos/x", remote: nil, branch: nil, sha: "0")
    let pack = Migrate.Pack(created: "now", fromHost: "h", home: home.path, menuServices: repo, modules: [], warnings: [])
    let s = Migrate.instructions(pack, [m], zip: "x.zip")
    #expect(s.contains("### Demo (`demo`)") && s.contains("- Sign in to the demo CLI."))
    #expect(!s.contains("Vercel") && !s.contains("WhatsApp"))
}

@Test func instructionsCloneFromRemoteAndUseTildePaths() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: home.appendingPathComponent("repo"), withIntermediateDirectories: true)
    let f = home.appendingPathComponent("repo/demo.menu-module.toml")
    let node = home.path + "/.nvm/bin/node"
    try "contract = 1\nid = \"demo\"\nname = \"Demo\"\nrun = [\"\(node)\"]\n".write(to: f, atomically: true, encoding: .utf8)
    let m = try Manifest.load(f, home: home.path)
    func text(remote: String?) -> String {
        let repo = Migrate.Repo(path: "repos/ms", remote: remote, branch: "main", sha: "abc123")
        let pack = Migrate.Pack(created: "now", fromHost: "oldhost", home: home.path, menuServices: repo, modules: [], warnings: [])
        return Migrate.instructions(pack, [m], zip: "x.zip")
    }
    let withRemote = text(remote: "https://example.com/ms.git")
    #expect(withRemote.contains("git clone https://example.com/ms.git ~/repos/ms"))
    #expect(!withRemote.contains(".bundle") && !withRemote.contains("oldhost"))
    #expect(withRemote.contains("menu-services `abc123`"))
    #expect(withRemote.contains("`~/.nvm/bin/node`") && !withRemote.contains(home.path))
    #expect(text(remote: nil).contains("git clone menu-services.bundle ~/repos/ms"))
}

@Test func keychainRoundTripKeepsSecretOutOfArgv() {
    let svc = "menu-services-test-\(UUID().uuidString)", secret = "p\"w\\ x'y"
    defer { Migrate.sh(["security", "delete-generic-password", "-s", svc, "-a", "acct"]) }
    #expect(Migrate.addKeychain(service: svc, account: "acct", secret: secret).status == 0)
    #expect(Migrate.sh(["security", "find-generic-password", "-s", svc, "-a", "acct", "-w"]).out == secret)
}
