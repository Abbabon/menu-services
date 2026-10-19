import Testing
import Foundation
@testable import MenuCore

private var fm: FileManager { .default }

private func tmpDir() -> URL {
    let d = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try! fm.createDirectory(at: d, withIntermediateDirectories: true)
    return d.resolvingSymlinksInPath()
}

private func registry() -> Registry {
    Registry(paths: Paths.current(environment: ["HOME": tmpDir().path]))
}

@discardableResult
private func mod(_ id: String, in dir: URL, file: String? = nil, port: Int? = nil) -> URL {
    try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let u = dir.appendingPathComponent(file ?? "\(id).menu-module.toml")
    try! ("contract = 1\nid = \"\(id)\"\nname = \"\(id)\"\nrun = [\"x\"]\n" + (port.map { "port = \($0)\n" } ?? ""))
        .write(to: u, atomically: true, encoding: .utf8)
    return u
}

@Test func installFileCreatesNamedSymlink() throws {
    let r = registry()
    let f = mod("alpha", in: tmpDir(), file: "weird.menu-module.toml")
    let ms = try r.install(f)
    #expect(ms.map(\.id) == ["alpha"])
    let link = r.paths.modulesDir.appendingPathComponent("alpha.menu-module.toml")
    #expect((try? fm.destinationOfSymbolicLink(atPath: link.path)) == f.path)
    #expect(r.installed().count == 1)
    _ = try r.install(f)  // same file: no-op
    #expect(r.installed().count == 1)
}

@Test func installDirWithTwoManifests() throws {
    let r = registry()
    let d = tmpDir()
    mod("a", in: d); mod("b", in: d.appendingPathComponent("sub"))
    #expect(try r.install(d).map(\.id).sorted() == ["a", "b"])
    #expect(r.installed().count == 2)
}

@Test func duplicateIdRefused() throws {
    let r = registry()
    try r.install(mod("dup", in: tmpDir()))
    #expect(throws: ManifestError.self) { try r.install(mod("dup", in: tmpDir())) }
    #expect(r.installed().count == 1)
    // two in one folder: nothing installed
    let r2 = registry()
    let d = tmpDir()
    mod("same", in: d); mod("same", in: d.appendingPathComponent("x"))
    #expect(throws: ManifestError.self) { try r2.install(d) }
    #expect(r2.installed().isEmpty)
}

@Test func duplicateLinkShownInvalid() throws {
    let r = registry()
    try fm.createDirectory(at: r.paths.modulesDir, withIntermediateDirectories: true)
    for (n, d) in [("1.menu-module.toml", tmpDir()), ("2.menu-module.toml", tmpDir())] {
        try fm.createSymbolicLink(at: r.paths.modulesDir.appendingPathComponent(n), withDestinationURL: mod("d", in: d))
    }
    let e = r.installed()
    #expect(e.count == 2)
    #expect((try? e[0].result.get()) != nil)
    #expect((try? e[1].result.get()) == nil)
}

@Test func removeUninstalls() throws {
    let r = registry()
    try r.install(mod("gone", in: tmpDir()))
    try r.remove(id: "gone")
    #expect(r.installed().isEmpty)
    #expect(throws: ManifestError.self) { try r.remove(id: "gone") }
}

@Test func scanSkipsJunk() throws {
    let r = registry()
    let d = tmpDir()
    mod("ok", in: d.appendingPathComponent("deep/er"))
    for skip in ["node_modules", ".git", ".venv", ".build", "dist", ".hidden"] { mod("s-\(skip.replacingOccurrences(of: ".", with: ""))", in: d.appendingPathComponent(skip)) }
    let real = tmpDir(); mod("linked", in: real)
    try fm.createSymbolicLink(at: d.appendingPathComponent("lnk"), withDestinationURL: real)
    #expect(r.scan(d).map(\.lastPathComponent) == ["ok.menu-module.toml"])
}

@Test func availableExcludesInstalledAndToleratesMissingSource() throws {
    let r = registry()
    let src = tmpDir()
    mod("in", in: src); mod("out", in: src)
    try r.addSource(src)
    try r.addSource(src)  // idempotent
    try r.addSource(URL(fileURLWithPath: "/nonexistent/dir"))
    #expect(r.sources().count == 2)
    try r.install(src.appendingPathComponent("in.menu-module.toml"))
    #expect(r.available().map(\.id) == ["out"])
    try r.removeSource(src)
    #expect(r.sources().map(\.path) == ["/nonexistent/dir"])
    #expect(r.available().isEmpty)
}

@Test func duplicatePortRefusedLikeDuplicateId() throws {
    let r = registry()
    try r.install(mod("one", in: tmpDir(), port: 8791))
    #expect(throws: ManifestError.self) { try r.install(mod("two", in: tmpDir(), port: 8791)) }
    try r.install(mod("three", in: tmpDir(), port: 8792))
    #expect(r.installed().count == 2)
    let d = tmpDir()  // two in one folder: nothing installed
    mod("a", in: d, port: 9000); mod("b", in: d.appendingPathComponent("x"), port: 9000)
    #expect(throws: ManifestError.self) { try r.install(d) }
    #expect(r.installed().count == 2)
    // a link added behind the registry's back: the second claimant is invalid
    try fm.createSymbolicLink(at: r.paths.modulesDir.appendingPathComponent("z.menu-module.toml"),
                              withDestinationURL: mod("zed", in: tmpDir(), port: 8791))
    let bad = r.installed().filter { (try? $0.result.get()) == nil }
    #expect(bad.count == 1 && "\(bad[0].result)".contains("duplicate port 8791"))
}

@Test func installRejectsFileWithoutSuffix() throws {
    let r = registry()
    let f = tmpDir().appendingPathComponent("alpha.toml")
    try "contract = 1\nid = \"alpha\"\nname = \"a\"\nrun = [\"x\"]\n".write(to: f, atomically: true, encoding: .utf8)
    #expect(throws: ManifestError.self) { try r.install(f) }
    #expect(r.installed().isEmpty)
}
