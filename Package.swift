// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Cleaner",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "DiskScan", targets: ["DiskScan"]),
        .executable(name: "dscan", targets: ["dscan"]),
        .executable(name: "Cleaner", targets: ["Cleaner"]),
    ],
    targets: [
        .target(name: "DiskScan"),
        .executableTarget(name: "dscan", dependencies: ["DiskScan"]),
        .executableTarget(name: "Cleaner", dependencies: ["DiskScan"], path: "Sources/CleanerApp"),
        .testTarget(name: "DiskScanTests", dependencies: ["DiskScan"]),
    ]
)
