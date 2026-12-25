// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Brokesh", platforms: [.macOS(.v15)], targets: [
    .target(name: "StudioContract", path: "packages/StudioContract/Sources/StudioContract"),
    .target(name: "StudioUI", dependencies: ["StudioContract"], path: "packages/StudioUI/Sources/StudioUI", resources: [.process("Resources")]),
    .target(name: "ShakespeareCore", dependencies: ["StudioContract"], path: "packages/ShakespeareCore/Sources/ShakespeareCore"),
    .target(name: "VideoWorkerCore", dependencies: ["StudioContract","ShakespeareCore"], path: "workers/video-worker/Sources/VideoWorkerCore"),
    .executableTarget(name: "StudioHub", dependencies: ["StudioUI","StudioContract"], path: "apps/StudioHubApp/Sources"),
    .executableTarget(name: "Shakespeare", dependencies: ["StudioUI","StudioContract","ShakespeareCore"], path: "apps/ShakespeareApp/Sources"),
    .executableTarget(name: "Render", dependencies: ["StudioUI","StudioContract"], path: "apps/RenderApp/Sources"),
    .executableTarget(name: "VideoWorker", dependencies: ["VideoWorkerCore","ShakespeareCore","StudioContract"], path: "workers/video-worker/Sources/VideoWorker"),
    .executableTarget(name: "ShakespeareWorker", dependencies: ["ShakespeareCore","StudioContract"], path: "workers/shakespeare-worker/Sources/ShakespeareWorker")
])
