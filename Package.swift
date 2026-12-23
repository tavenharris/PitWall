// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PitWallSpatialCore",
    platforms: [
        .macOS(.v15),
        .visionOS(.v2)
    ],
    products: [
        .library(name: "PitWallShared", targets: ["PitWallShared"]),
        .library(name: "PitWallDataEngine", targets: ["PitWallDataEngine"])
    ],
    targets: [
        .target(
            name: "PitWallShared",
            path: "Sources/Shared"
        ),
        .target(
            name: "PitWallDataEngine",
            dependencies: ["PitWallShared"],
            path: "Sources/DataEngine"
        ),
        .testTarget(
            name: "DataEngineTests",
            dependencies: ["PitWallDataEngine", "PitWallShared"],
            path: "Tests/DataEngineTests"
        )
    ]
)
