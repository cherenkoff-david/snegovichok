// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Snegovichok",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "Snegovichok", targets: ["SnowApp"])
    ],
    targets: [
        .executableTarget(
            name: "SnowApp",
            dependencies: ["SnowOverlay", "SnowEngine", "WindowSource", "SnowUI"],
            path: "Sources/SnowApp"
        ),
        .target(
            name: "SnowEngine",
            path: "Sources/SnowEngine",
            resources: [
                .process("Shaders.metal")
            ]
        ),
        .target(
            name: "SnowOverlay",
            dependencies: ["SnowEngine", "WindowSource"],
            path: "Sources/SnowOverlay"
        ),
        .target(
            name: "WindowSource",
            path: "Sources/WindowSource"
        ),
        .target(
            name: "SnowUI",
            dependencies: ["SnowEngine", "SnowOverlay", "WindowSource"],
            path: "Sources/SnowUI"
        )
    ]
)
