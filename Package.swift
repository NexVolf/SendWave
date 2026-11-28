// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SendWave",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "SendWave", targets: ["EdgeBar"]),
        .library(name: "EdgeBarCore", targets: ["EdgeBarCore"])
    ],
    dependencies: [
        .package(url: "https://github.com/Kyome22/OpenMultitouchSupport.git", exact: "4.0.0")
    ],
    targets: [
        .target(
            name: "EdgeBarCore",
            resources: [
                .process("Resources")
            ]
        ),
        .executableTarget(
            name: "EdgeBar",
            dependencies: [
                "EdgeBarCore",
                .product(name: "OpenMultitouchSupport", package: "OpenMultitouchSupport")
            ],
            resources: [
                .copy("Shaders/PortalShaders.metal")
            ]
        ),
        .testTarget(
            name: "EdgeBarCoreTests",
            dependencies: ["EdgeBarCore"]
        )
    ]
)
