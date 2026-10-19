import Foundation

public struct Paths: Sendable {
    public let configDir, modulesDir, sourcesFile, stateRoot: URL

    public static func home(_ env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        env["HOME"] ?? NSHomeDirectory()
    }

    public static func current(environment: [String: String] = ProcessInfo.processInfo.environment) -> Paths {
        let h = URL(fileURLWithPath: home(environment))
        let cfg = h.appendingPathComponent(".config/menu-services")
        return Paths(configDir: cfg,
                     modulesDir: cfg.appendingPathComponent("modules"),
                     sourcesFile: cfg.appendingPathComponent("sources.txt"),
                     stateRoot: h.appendingPathComponent(".local/state/menu-services"))
    }

    public func stateDir(_ id: String) -> URL { stateRoot.appendingPathComponent(id) }
}
