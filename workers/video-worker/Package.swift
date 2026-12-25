// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VideoWorker",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "VideoWorkerCore", targets: ["VideoWorkerCore"]),
        .executable(name: "video-worker", targets: ["VideoWorker"])
    ],
    dependencies: [
        .package(path: "../../packages/StudioContract"),
        .package(path: "../../packages/ShakespeareCore")
    ],
    targets: [
        .target(
            name: "VideoWorkerCore",
            dependencies: [
                .product(name: "StudioContract", package: "StudioContract"),
                .product(name: "ShakespeareCore", package: "ShakespeareCore")
            ]
        ),
        .executableTarget(
            name: "VideoWorker",
            dependencies: [
                "VideoWorkerCore",
                .product(name: "StudioContract", package: "StudioContract"),
                .product(name: "ShakespeareCore", package: "ShakespeareCore")
            ]
        ),
        .testTarget(
            name: "VideoWorkerTests",
            dependencies: [
                "VideoWorkerCore",
                .product(name: "StudioContract", package: "StudioContract"),
                .product(name: "ShakespeareCore", package: "ShakespeareCore")
            ]
        )
    ]
)
