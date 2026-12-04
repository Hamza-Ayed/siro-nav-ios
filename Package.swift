// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SiroNav",
    defaultLocalization: "ar",
    platforms: [
        .iOS(.v14),
        .macOS(.v12)
    ],
    products: [
        .library(
            name: "SiroNav",
            targets: ["SiroNav"]),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "SiroNav",
            dependencies: [],
            path: "Sources/SiroNav",
            // copy keeps audio/ar and audio/ar_female apart (process flattened them; both packs share file names)
            resources: [
                .copy("Resources/audio"),
                .process("Resources/map_icons")
            ]
        ),
        .executableTarget(
            name: "SampleApp",
            dependencies: ["SiroNav"],
            path: "SampleApp/Sources"
        ),
        .testTarget(
            name: "SiroNavTests",
            dependencies: ["SiroNav"],
            path: "Tests/SiroNavTests",
            resources: [.copy("Fixtures")]
        )
    ]
)
