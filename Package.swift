// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Hoardscope",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DiskScan", targets: ["DiskScan"]),
        .executable(name: "dscan", targets: ["dscan"]),
        .executable(name: "Hoardscope", targets: ["Hoardscope"]),
    ],
    dependencies: [
        // In-app updates (the app only; the engine and dscan have no dependencies).
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1"),
    ],
    targets: [
        .target(name: "DiskScan"),
        .executableTarget(name: "dscan", dependencies: ["DiskScan"]),
        .executableTarget(name: "Hoardscope",
                          dependencies: ["DiskScan", .product(name: "Sparkle", package: "Sparkle")],
                          path: "Sources/Hoardscope"),
        .testTarget(name: "DiskScanTests", dependencies: ["DiskScan"]),
    ]
)
