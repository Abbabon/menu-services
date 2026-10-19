import Foundation

public struct Registry: Sendable {
    public struct Entry: Sendable {
        public let link: URL
        public let result: Result<Manifest, Error>
    }

    public let paths: Paths
    static let suffix = ".menu-module.toml"
    static let skipDirs: Set<String> = [".git", "node_modules", ".venv", ".build", "dist"]

    public init(paths: Paths) { self.paths = paths }

    private var fm: FileManager { .default }

    private func linkURL(_ id: String) -> URL { paths.modulesDir.appendingPathComponent(id + Registry.suffix) }

    public func installed() -> [Entry] {
        let names = ((try? fm.contentsOfDirectory(atPath: paths.modulesDir.path)) ?? [])
            .filter { $0.hasSuffix(Registry.suffix) }.sorted()
        var seen = Set<String>(), ports = Set<Int>()
        return names.map { n in
            let link = paths.modulesDir.appendingPathComponent(n)
            do {
                let m = try Manifest.load(link)
                guard seen.insert(m.id).inserted else { throw ManifestError("duplicate id '\(m.id)' (\(m.file.path))") }
                if let p = m.port, !ports.insert(p).inserted { throw ManifestError("duplicate port \(p) (\(m.file.path))") }
                return Entry(link: link, result: .success(m))
            } catch { return Entry(link: link, result: .failure(error)) }
        }
    }

    private func installedIds() -> Set<String> {
        Set(installed().compactMap { try? $0.result.get().id })
    }

    public func available() -> [Manifest] {
        var seen = installedIds()
        var out: [Manifest] = []
        for src in sources() {
            for f in scan(src) {
                if let m = try? Manifest.load(f), seen.insert(m.id).inserted { out.append(m) }
            }
        }
        return out
    }

    public func scan(_ dir: URL) -> [URL] {
        var out: [URL] = []
        func walk(_ d: URL) {
            let kids = ((try? fm.contentsOfDirectory(at: d, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey])) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for k in kids {
                let name = k.lastPathComponent
                if name.hasPrefix(".") { continue }
                let v = try? k.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if v?.isDirectory == true && v?.isSymbolicLink != true {
                    if !Registry.skipDirs.contains(name) { walk(k) }
                } else if name.hasSuffix(Registry.suffix) {
                    out.append(k)
                }
            }
        }
        walk(dir)
        return out
    }

    @discardableResult
    public func install(_ path: URL) throws -> [Manifest] {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path.path, isDirectory: &isDir) else { throw ManifestError("no such path: \(path.path)") }
        if !isDir.boolValue && !path.lastPathComponent.hasSuffix(Registry.suffix) {
            throw ManifestError("\(path.lastPathComponent) is not a manifest: the file name must end in \(Registry.suffix)")
        }
        let files = isDir.boolValue ? scan(path) : [path]
        guard !files.isEmpty else { throw ManifestError("no *\(Registry.suffix) found in \(path.path)") }
        let ms = try files.map { try Manifest.load($0) }

        // Validate everything first so a refusal installs nothing.
        var firstFile: [String: URL] = [:]
        var portOwner: [Int: String] = [:]  // port -> id, installed modules first
        for case .success(let m) in installed().map(\.result) { if let p = m.port { portOwner[p] = m.id } }
        for m in ms {
            if let other = firstFile[m.id], other != m.file {
                throw ManifestError("duplicate id '\(m.id)': \(other.path) and \(m.file.path)")
            }
            firstFile[m.id] = m.file
            if let p = m.port {
                if let owner = portOwner[p], owner != m.id { throw ManifestError("port \(p) of '\(m.id)' is already used by '\(owner)'") }
                portOwner[p] = m.id
            }
            let link = linkURL(m.id)
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil || fm.fileExists(atPath: link.path) {
                guard let cur = try? Manifest.load(link), cur.file == m.file else {
                    throw ManifestError("id '\(m.id)' is already installed from a different file")
                }
            }
        }
        try fm.createDirectory(at: paths.modulesDir, withIntermediateDirectories: true)
        for m in ms {
            let link = linkURL(m.id)
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil {
                try fm.createSymbolicLink(at: link, withDestinationURL: m.file)
            }
        }
        return ms
    }

    public func remove(id: String) throws {
        // Match by manifest id first (link name may differ), then by link name (covers broken links).
        let link = installed().first { (try? $0.result.get().id) == id }?.link ?? linkURL(id)
        guard (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil || fm.fileExists(atPath: link.path)
        else { throw ManifestError("'\(id)' is not installed") }
        try fm.removeItem(at: link)
    }

    public func sources() -> [URL] {
        ((try? String(contentsOf: paths.sourcesFile, encoding: .utf8)) ?? "")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { URL(fileURLWithPath: $0) }
    }

    private func write(sources: [URL]) throws {
        try fm.createDirectory(at: paths.configDir, withIntermediateDirectories: true)
        try (sources.map(\.path).joined(separator: "\n") + (sources.isEmpty ? "" : "\n"))
            .write(to: paths.sourcesFile, atomically: true, encoding: .utf8)
    }

    public func addSource(_ dir: URL) throws {
        let d = dir.standardizedFileURL
        let cur = sources()
        if !cur.contains(where: { $0.path == d.path }) { try write(sources: cur + [d]) }
    }

    public func removeSource(_ dir: URL) throws {
        let d = dir.standardizedFileURL
        try write(sources: sources().filter { $0.path != d.path })
    }
}
