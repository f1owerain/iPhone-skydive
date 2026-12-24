// swift-tools-version: 6.0
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PackageDescription

let package = Package(
    name: "CellUse",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CellUse", targets: ["CellUse"]),
        .library(name: "CellUseTunnel", targets: ["CellUseTunnel"]),
        .library(name: "CellUseEmbeddedTunnel", targets: ["CellUseEmbeddedTunnel"])
    ],
    targets: [
        .target(name: "CellUse"),
        // Personal Team builds link only the passive route client.
        .target(name: "CellUseTunnel"),
        .target(name: "CellUseEmbeddedTunnel", dependencies: ["CellUseTunnel"]),
        .testTarget(name: "CellUseTests", dependencies: ["CellUse"]),
        .testTarget(name: "CellUseTunnelTests", dependencies: ["CellUseTunnel"])
    ]
)
