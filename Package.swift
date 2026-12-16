// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "HookViz",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "HookViz", targets: ["HookViz"]),
        .executable(name: "HookAgent", targets: ["HookAgent"]),
        .executable(name: "HookDaemon", targets: ["HookDaemon"]),
        .executable(name: "hookctl", targets: ["HookCtl"])
    ],
    dependencies: [.package(url: "https://github.com/LebJe/TOMLKit.git", exact: "0.6.0")],
    targets: [
        .systemLibrary(name: "CSQLite", pkgConfig: "sqlite3"),
        .target(name: "HookCore", dependencies: ["CSQLite", .product(name: "TOMLKit", package: "TOMLKit")]),
        .executableTarget(name: "HookViz", dependencies: ["HookCore"]),
        .executableTarget(name: "HookAgent", dependencies: ["HookCore"]),
        .executableTarget(name: "HookDaemon", dependencies: ["HookCore"]),
        .executableTarget(name: "HookCtl", dependencies: ["HookCore"]),
        .testTarget(name: "HookCoreTests", dependencies: ["HookCore"])
    ]
)
