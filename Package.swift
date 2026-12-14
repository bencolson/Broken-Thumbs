// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "BrokenThumbs",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "BrokenThumbsCore",
            targets: ["BrokenThumbsCore"]
        )
    ],
    targets: [
        .target(
            name: "BrokenThumbsCore",
            path: "Sources/BrokenThumbsCore"
        ),
        .testTarget(
            name: "BrokenThumbsCoreTests",
            dependencies: ["BrokenThumbsCore"],
            path: "Tests/BrokenThumbsCoreTests"
        )
    ]
)
