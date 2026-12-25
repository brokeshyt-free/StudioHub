// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ShakespeareWorker",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "shakespeare-worker", targets: ["ShakespeareWorker"])
    ],
    dependencies: [
        .package(path: "../../packages/StudioContract"),
        .package(path: "../../packages/ShakespeareCore")
    ],
    targets: [
        .executableTarget(
            name: "ShakespeareWorker",
            dependencies: [
                .product(name: "StudioContract", package: "StudioContract"),
                .product(name: "ShakespeareCore", package: "ShakespeareCore")
            ]
        )
    ]
)
