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
    targets: [
        .target(name: "DiskScan"),
        .executableTarget(name: "dscan", dependencies: ["DiskScan"]),
        .executableTarget(name: "Hoardscope", dependencies: ["DiskScan"], path: "Sources/Hoardscope"),
        .testTarget(name: "DiskScanTests", dependencies: ["DiskScan"]),
    ]
)
