// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "Nexora",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "Nexora", targets: ["ClashGlass"]),
        .executable(name: "NexoraTUNHelper", targets: ["NexoraTUNHelper"])
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", exact: "6.2.2"),
        .package(
            url: "https://github.com/sparkle-project/Sparkle",
            exact: "2.10.1"
        )
    ],
    targets: [
        .target(name: "NexoraRuntime"),
        .target(name: "NexoraTUNSupport", dependencies: [.product(name: "Yams", package: "Yams")]),
        .executableTarget(name: "NexoraTUNHelper", dependencies: ["NexoraTUNSupport"]),
        .target(
            name: "ClashGlassCore",
            dependencies: ["NexoraRuntime", "NexoraTUNSupport", .product(name: "Yams", package: "Yams")],
            path: "Sources/ClashGlassCore"
        ),
        .executableTarget(
            name: "ClashGlass",
            dependencies: [
                "ClashGlassCore",
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/ClashGlass",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "ClashGlassTests",
            dependencies: ["ClashGlassCore", "NexoraTUNSupport"],
            path: "Tests/ClashGlassTests"
        )
    ]
)
