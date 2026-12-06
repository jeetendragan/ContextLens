// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ContextLens",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "ContextLens",
            path: "Sources/ContextLens"
        )
    ]
)
