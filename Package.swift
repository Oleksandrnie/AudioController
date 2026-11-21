// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioController",
    platforms: [.macOS("27.2.1")],
    products: [.executable(name: "AudioController", targets: ["AudioController"])],
    targets: [.executableTarget(name: "AudioController", path: "Sources/AudioController")]
)
