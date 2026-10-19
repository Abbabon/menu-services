// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "MenuServices",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/LebJe/TOMLKit", exact: "0.6.0")],
    targets: [
        .target(name: "MenuCore", dependencies: ["TOMLKit"]),
        .executableTarget(name: "MenuServices", dependencies: ["MenuCore"]),
        .testTarget(name: "MenuCoreTests", dependencies: ["MenuCore"]),
    ]
)
