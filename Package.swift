// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "LocalCast",
    platforms: [.macOS("14.2")],
    products: [
        .executable(name: "localcast", targets: ["localcast"]),
        .executable(name: "LocalCastApp", targets: ["LocalCastApp"]),
    ],
    targets: [
        .target(name: "VirtualDisplayShim", linkerSettings: [.linkedFramework("CoreGraphics")]),
        .target(name: "LocalCastCore", dependencies: ["VirtualDisplayShim"]),
        .executableTarget(name: "localcast", dependencies: ["LocalCastCore"]),
        .executableTarget(name: "LocalCastApp", dependencies: ["LocalCastCore"]),
        .testTarget(name: "LocalCastCoreTests", dependencies: ["LocalCastCore"]),
    ]
)
