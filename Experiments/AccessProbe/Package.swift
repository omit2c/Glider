// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AccessProbe",
    platforms: [.macOS(.v15)],
    dependencies: [.package(path: "../../Engine")],
    targets: [
        .executableTarget(
            name: "AccessProbe",
            dependencies: [
                .product(name: "GliderEngine", package: "Engine"),
                .product(name: "ICloudProbe", package: "Engine"),
            ]
        ),
    ]
)
