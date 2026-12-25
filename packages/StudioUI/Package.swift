// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioUI",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "StudioUI", targets: ["StudioUI"])
    ],
    dependencies: [
        .package(path: "../StudioContract")
    ],
    targets: [
        .target(
            name: "StudioUI",
            dependencies: [
                .product(name: "StudioContract", package: "StudioContract")
            ],
            resources: [
                .process("Resources")
            ]
        ),
        .testTarget(
            name: "StudioUITests",
            dependencies: [
                "StudioUI",
                .product(name: "StudioContract", package: "StudioContract")
            ]
        )
    ]
)
