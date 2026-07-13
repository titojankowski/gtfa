// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GTFA",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "GTFA",
            path: "Sources/GTFA"
        )
    ]
)
