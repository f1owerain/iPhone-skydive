// swift-tools-version: 6.2
 // Adapted for SkyPhone from Mobile Dive (c) 2026 PallavAg, Apache-2.0.
import PackageDescription

// The better voice, kept apart so the app builds and tests without it.
let package = Package(
    name: "SkyVoice",
    platforms: [.iOS("27.0"), .macOS("15.0")],
    products: [.library(name: "SkyVoice", targets: ["SkyVoice"])],
    dependencies: [
        // Without its number reader, which brings a second Rust runtime.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.8", traits: ["TTS"]),
    ],
    targets: [
        .target(name: "SkyVoice", dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
                swiftSettings: [.swiftLanguageMode(.v5)]),
    ]
)
