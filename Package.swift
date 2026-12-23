// swift-tools-version: 6.0
// Modified by f1owerain for iPhone-skydive. See CHANGELOG.md.
import PackageDescription

let package = Package(
    name: "CellUse",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "CellUse", targets: ["CellUse"]),
        .library(name: "CellUseTunnel", targets: ["CellUseTunnel"])
    ],
    targets: [
        .target(name: "CellUse"),
        // The trial uses only an existing external route and the Shadowrocket URL.
        .target(name: "CellUseTunnel", exclude: [
            "CellUsePacketTunnelProvider.swift", "CellUseTunnelController.swift"
        ]),
        .testTarget(name: "CellUseTests", dependencies: ["CellUse"]),
        .testTarget(name: "CellUseTunnelTests", dependencies: ["CellUseTunnel"])
    ]
)
