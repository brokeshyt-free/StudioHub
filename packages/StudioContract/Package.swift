// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "StudioContract",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "StudioContract", targets: ["StudioContract"]),
        .executable(name: "lease-probe", targets: ["LeaseProbe"])
    ],
    targets: [
        .target(
            name: "StudioContract",
            dependencies: []
        ),
        .executableTarget(
            name: "LeaseProbe",
            dependencies: ["StudioContract"]
        ),
        .testTarget(
            name: "StudioContractTests",
            dependencies: ["StudioContract", "LeaseProbe"]
        )
    ]
)
