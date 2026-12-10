// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "MaxMusicLocal",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "MaxMusicLocal", targets: ["MaxMusicLocal"])],
    targets: [
        .executableTarget(
            name: "MaxMusicLocal",
            swiftSettings: [.unsafeFlags(["-Osize"], .when(configuration: .release))]
        )
    ]
)
