// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ShakespeareCore",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "ShakespeareCore", targets: ["ShakespeareCore"])
    ],
    dependencies: [
        .package(path: "../StudioContract")
    ],
    targets: [
        .target(
            name: "ShakespeareCore",
            dependencies: [
                .product(name: "StudioContract", package: "StudioContract")
            ]
        ),
        .testTarget(
            name: "ShakespeareCoreTests",
            dependencies: ["ShakespeareCore", "StudioContract"]
        )
    ]
)
