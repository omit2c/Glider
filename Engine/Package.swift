// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Engine",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "GliderEngine", targets: ["GliderEngine"]),
        .library(name: "GliderState", targets: ["GliderState"]),
        .library(name: "GliderPhotos", targets: ["GliderPhotos"]),
        .library(name: "ICloudProbe", targets: ["ICloudProbe"]),
        .executable(name: "glider-dev", targets: ["glider-dev"]),
    ],
    targets: [
        .target(name: "GliderEngine"),
        .target(name: "GliderState", dependencies: ["GliderEngine"]),
        .target(name: "GliderPhotos", dependencies: ["GliderEngine"]),
        .target(name: "ICloudProbe", dependencies: ["GliderEngine"]),
        .target(name: "SMBProbe", dependencies: ["GliderEngine"]),
        .executableTarget(name: "glider-dev", dependencies: ["GliderEngine", "ICloudProbe", "SMBProbe"]),
        .testTarget(name: "GliderEngineTests", dependencies: ["GliderEngine", "glider-dev"]),
        .testTarget(name: "GliderStateTests", dependencies: ["GliderState"]),
        .testTarget(name: "ProbeTests", dependencies: ["ICloudProbe", "SMBProbe"]),
    ]
)
